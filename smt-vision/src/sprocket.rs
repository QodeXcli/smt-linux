//! EIA-481 sprocket-hole auto-teach: find the tape's sprocket hole with the
//! top camera and derive the pocket centre from the standard's fixed offsets,
//! instead of imaging the part itself.
//!
//! A black part on black carrier tape is invisible to the part detector; the
//! sprocket hole is not. EIA-481 fixes the geometry exactly: the hole is
//! **1.50 mm** in diameter on a **4.00 mm** pitch along the tape, and the
//! pocket centre sits a fixed distance from the hole centre — **3.50 mm**
//! across the tape for 8 mm tape, and along the tape either aligned with a
//! hole or **2.00 mm** away for 2 mm pocket pitch (0201/0402). One frame
//! therefore gives the pick point to the hole fit's sub-pixel accuracy
//! (target: under 20 µm, once the top-camera scale is validated by the
//! nine-point routine — an unvalidated scale makes the derived point
//! non-authoritative, exactly as in [`crate::pipeline::align`]).
//!
//! # What this module does NOT know
//!
//! Which side of the hole the pocket sits on (the tape may be loaded either
//! way round in the feeder) and, for 2 mm pitch, whether the pocket aligns
//! with a hole or sits half a hole-pitch away. [`pocket_candidates_from_sprocket`]
//! therefore returns **every** candidate; the caller verifies each one with
//! the part detector ([`crate::subpixel::align_chip_subpixel`]) and takes the
//! one with a part in it. A candidate is never trusted on geometry alone.
//!
//! # Polarity
//!
//! [`detect_sprocket_hole`] wraps [`crate::subpixel::detect_fiducial_subpixel`],
//! whose centroid stage keys on bright pixels. A bright hole on a darker
//! surround is the designed case; a dark hole on bright tape still centres
//! (the bright surround is symmetric around it) and the calipers are
//! gradient-based, so both polarities are expected to work — the unit tests
//! below prove both on synthetic frames. If the host shows otherwise, the
//! frame must be inverted before calling, not the detector rewritten.

use crate::frame::GrayFrame;
use crate::matcher::MatchOutcome;
use crate::subpixel::detect_fiducial_subpixel;

/// Sprocket-hole diameter in EIA-481 carrier tape: exactly 1.50 mm.
pub const SPROCKET_HOLE_DIAMETER_MM: f64 = 1.50;

/// Sprocket-hole pitch along the tape: 4.00 mm.
pub const SPROCKET_HOLE_PITCH_MM: f64 = 4.00;

/// Pocket-centre to sprocket-hole-centre distance across the tape, 8 mm tape: 3.50 mm.
pub const POCKET_TO_SPROCKET_LATERAL_MM_8MM: f64 = 3.50;

/// Longitudinal pocket offset for 2 mm pocket pitch: the pocket centre is
/// either aligned with a sprocket hole (0) or half a hole-pitch away (2.00 mm).
pub const POCKET_LONGITUDINAL_OFFSET_MM_2MM_PITCH: f64 = 2.00;

/// The tape geometry the auto-teach knows. Only 8 mm tape is specified here:
/// any other width is refused (`None`) rather than guessed — the lateral
/// offset is width-specific in EIA-481 and this machine's feeders are 8 mm.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TapeGeometry {
    /// Carrier tape width, millimetres (8.0).
    pub tape_width_mm: f64,
    /// Pocket pitch along the tape, millimetres (2.0 or 4.0).
    pub pocket_pitch_mm: f64,
    /// Across-tape distance from the sprocket-hole centreline to the pocket centre.
    pub lateral_offset_mm: f64,
    /// Along-tape offsets of the pocket centre from the nearest sprocket hole.
    /// One entry for 4 mm pitch (aligned); two for 2 mm pitch (0 or 2.00 mm).
    pub longitudinal_offsets_mm: [f64; 2],
    /// How many of `longitudinal_offsets_mm` are real (1 or 2).
    pub longitudinal_count: usize,
}

/// The tape geometry for (`tape_width_mm`, `pocket_pitch_mm`), or `None`
/// when the combination is not specified — refusing is correct, because the
/// lateral offset is width-specific and the longitudinal phase is
/// pitch-specific, and a guessed offset is a part placed 2 mm off.
#[must_use]
pub fn tape_geometry(tape_width_mm: f64, pocket_pitch_mm: f64) -> Option<TapeGeometry> {
    let lateral_offset_mm = match tape_width_mm {
        w if (w - 8.0).abs() < 1e-9 => POCKET_TO_SPROCKET_LATERAL_MM_8MM,
        _ => return None,
    };
    let (longitudinal_offsets_mm, longitudinal_count) = match pocket_pitch_mm {
        p if (p - 4.0).abs() < 1e-9 => ([0.0, 0.0], 1),
        p if (p - 2.0).abs() < 1e-9 => ([0.0, POCKET_LONGITUDINAL_OFFSET_MM_2MM_PITCH], 2),
        _ => return None,
    };
    Some(TapeGeometry {
        tape_width_mm,
        pocket_pitch_mm,
        lateral_offset_mm,
        longitudinal_offsets_mm,
        longitudinal_count,
    })
}

/// Every candidate pocket centre for a measured sprocket-hole centre, in
/// machine millimetres.
///
/// `feed_dir` is the unit vector of the tape feed direction in machine XY
/// (the direction the tape advances when the feeder fires). The lateral
/// direction is its perpendicular; both lateral signs are returned because
/// the tape may be loaded either way round, and both longitudinal phases for
/// 2 mm pitch. The caller verifies each candidate with the part detector.
/// Returns an empty vector when `feed_dir` is not a usable direction.
#[must_use]
pub fn pocket_candidates_from_sprocket(
    hole_x_mm: f64,
    hole_y_mm: f64,
    feed_dir: (f64, f64),
    tape: TapeGeometry,
) -> Vec<(f64, f64)> {
    let len = (feed_dir.0 * feed_dir.0 + feed_dir.1 * feed_dir.1).sqrt();
    if !len.is_finite() || len < 1e-9 {
        return Vec::new();
    }
    let feed = (feed_dir.0 / len, feed_dir.1 / len);
    // Perpendicular: (-y, x). Both signs are candidates.
    let lateral = (-feed.1, feed.0);
    let mut out = Vec::with_capacity(4);
    for sign in [1.0, -1.0] {
        for i in 0..tape.longitudinal_count {
            let Some(long) = tape.longitudinal_offsets_mm.get(i) else {
                continue;
            };
            out.push((
                hole_x_mm + sign * tape.lateral_offset_mm * lateral.0 + long * feed.0,
                hole_y_mm + sign * tape.lateral_offset_mm * lateral.1 + long * feed.1,
            ));
        }
    }
    out
}

/// Find the 1.50 mm EIA-481 sprocket hole in a top-camera frame, sub-pixel.
///
/// `seed_px` is the expected hole position in the frame (the gantry is parked
/// over the nominal pick point, so the hole is near the frame centre);
/// `px_to_mm` is the validated top-camera scale. The hole must be resolvable:
/// at `px_to_mm >= 0.25` the 0.75 mm radius is under 3 px and the detector
/// refuses rather than fitting noise.
///
/// Returns the hole centre in pixels with its fit sigma — the caller converts
/// to machine millimetres at the gantry position and derives the pocket
/// candidates from it.
#[must_use]
pub fn detect_sprocket_hole(
    frame: &GrayFrame,
    seed_px: (f64, f64),
    px_to_mm: f64,
    min_gradient: f64,
) -> MatchOutcome {
    if !px_to_mm.is_finite() || px_to_mm <= 0.0 {
        return MatchOutcome::Error("px_to_mm must be positive and finite".to_owned());
    }
    let expected_radius_px = (SPROCKET_HOLE_DIAMETER_MM / 2.0) / px_to_mm;
    if expected_radius_px < 3.0 {
        return MatchOutcome::Error(format!(
            "sprocket hole radius {expected_radius_px:.1} px at {px_to_mm} mm/px is below the 3 px fit minimum — the top-camera scale is too coarse for a 1.50 mm hole"
        ));
    }
    // The hole diameter is exact to the standard, but thresholding moves the
    // apparent edge; allow 0.15 mm of radius tolerance.
    let radius_tol_px = (0.15 / px_to_mm).max(1.0);
    detect_fiducial_subpixel(frame, seed_px, expected_radius_px, radius_tol_px, min_gradient)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::camera::{CameraId, FrameHandle};
    use smt_contract::time::TimePoint;

    fn frame_with_disc(
        width: u32,
        height: u32,
        cx: f64,
        cy: f64,
        radius_px: f64,
        bright_disc: bool,
    ) -> GrayFrame {
        // Same construction as the HIL fiducial renderer: a smooth 1-px
        // anti-aliased edge, which is what a real camera frame looks like
        // (optics blur) and what the sub-pixel calipers interpolate. A hard
        // binary edge quantises the fit by ~0.5 px.
        let (bg, fg) = if bright_disc { (20.0, 220.0) } else { (220.0, 20.0) };
        let mut pixels = vec![bg as u8; (width * height) as usize];
        for y in 0..height {
            for x in 0..width {
                let d = (f64::from(x) - cx).hypot(f64::from(y) - cy);
                let edge = ((radius_px - d) + 0.5).clamp(0.0, 1.0);
                let val = bg + (fg - bg) * edge;
                let idx = (y * width + x) as usize;
                // x < width and y < height by the loop bounds, so the index
                // is in range; the get_mut keeps the no-indexing rule.
                *pixels.get_mut(idx).expect("loop bounds keep the index in range") =
                    val.round().clamp(0.0, 255.0) as u8;
            }
        }
        let handle = FrameHandle {
            camera: CameraId::TopMark,
            frame_id: 1,
            triggered_at: TimePoint::START,
            ready_at: TimePoint::from_nanos(5_000_000),
            width_px: width,
            height_px: height,
        };
        GrayFrame::new(handle, pixels).expect("frame builds")
    }

    #[test]
    fn eight_mm_two_mm_pitch_gives_four_candidates() {
        let tape = tape_geometry(8.0, 2.0).expect("8 mm / 2 mm is specified");
        // Feed along +Y (the feeder's long axis): lateral is ±X.
        let cands = pocket_candidates_from_sprocket(-100.0, -400.0, (0.0, 1.0), tape);
        assert_eq!(cands.len(), 4);
        // Lateral ±3.50 mm, longitudinal 0 or +2.00 mm in the feed direction.
        assert!(cands.contains(&(-103.5, -400.0)));
        assert!(cands.contains(&(-96.5, -400.0)));
        assert!(cands.contains(&(-103.5, -398.0)));
        assert!(cands.contains(&(-96.5, -398.0)));
    }

    #[test]
    fn eight_mm_four_mm_pitch_gives_two_candidates() {
        let tape = tape_geometry(8.0, 4.0).expect("8 mm / 4 mm is specified");
        let cands = pocket_candidates_from_sprocket(0.0, 0.0, (1.0, 0.0), tape);
        assert_eq!(cands.len(), 2);
        assert!(cands.contains(&(0.0, 3.5)));
        assert!(cands.contains(&(0.0, -3.5)));
    }

    #[test]
    fn unknown_tape_or_pitch_is_refused_not_guessed() {
        assert_eq!(tape_geometry(12.0, 2.0), None, "12 mm tape has no specified offset");
        assert_eq!(tape_geometry(8.0, 1.0), None, "1 mm pitch has no specified phase");
        assert_eq!(tape_geometry(8.0, 2.0).expect("known").longitudinal_count, 2);
        let tape = tape_geometry(8.0, 2.0).expect("known");
        assert!(pocket_candidates_from_sprocket(0.0, 0.0, (0.0, 0.0), tape).is_empty());
        assert!(pocket_candidates_from_sprocket(0.0, 0.0, (f64::NAN, 0.0), tape).is_empty());
    }

    #[test]
    fn the_hole_detector_finds_a_bright_disc_to_subpixel_accuracy() {
        // 0.05 mm/px: the 1.50 mm hole is 15 px in radius.
        let frame = frame_with_disc(160, 120, 80.35, 59.72, 15.0, true);
        match detect_sprocket_hole(&frame, (80.0, 60.0), 0.05, 10.0) {
            MatchOutcome::Found(d) => {
                assert!((d.position_px.0 - 80.35).abs() < 0.15, "dx={}", d.position_px.0);
                assert!((d.position_px.1 - 59.72).abs() < 0.15, "dy={}", d.position_px.1);
                assert!(d.sigma_px.0 < 0.5, "sigma={:?}", d.sigma_px);
            }
            other => panic!("expected the hole, got {other:?}"),
        }
    }

    #[test]
    fn the_hole_detector_finds_a_dark_hole_on_bright_tape() {
        // The physical hole is dark (a through-hole) on bright tape: the
        // centroid stage keys on the bright surround, which is symmetric
        // around the hole, and the calipers are gradient-based.
        let frame = frame_with_disc(160, 120, 80.35, 59.72, 15.0, false);
        match detect_sprocket_hole(&frame, (80.0, 60.0), 0.05, 10.0) {
            MatchOutcome::Found(d) => {
                assert!((d.position_px.0 - 80.35).abs() < 0.3, "dx={}", d.position_px.0);
                assert!((d.position_px.1 - 59.72).abs() < 0.3, "dy={}", d.position_px.1);
            }
            other => panic!("expected the dark hole, got {other:?}"),
        }
    }

    #[test]
    fn a_too_coarse_scale_refuses_rather_than_fitting_noise() {
        let frame = frame_with_disc(160, 120, 80.0, 60.0, 2.0, true);
        match detect_sprocket_hole(&frame, (80.0, 60.0), 0.30, 10.0) {
            MatchOutcome::Error(_) => {}
            other => panic!("expected a refusal for a 2.5 px hole, got {other:?}"),
        }
    }
}
