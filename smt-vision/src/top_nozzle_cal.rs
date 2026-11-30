//! Top-camera (`TopMark`) <-> 12-nozzle offset calibration, click-to-center math,
//! feeder auto-nudge from bottom-camera proof, and dry-verify pad overlay projection.
//!
//! Pure Rust, zero `unsafe`, zero slice indexing, fully unit-tested.
//!
//! # Sign conventions (read before touching the negation in
//! [`click_to_center_gantry_delta`])
//!
//! Both camera mountings negate the fitted offset, for different physical
//! reasons, and the two match arms are intentionally identical:
//!
//! * `GantryMountedTop`: the camera rides the gantry and looks at a stationary
//!   target. Moving the gantry by `+dG` shifts the target's image by
//!   `+fit.map_offset(dG)`, so cancelling an observed image offset costs
//!   `-fit.map_offset(du, dv)` of gantry motion.
//! * `BedMountedBottom`: the camera is fixed to the bed and looks at a part
//!   riding the gantry. The part's displacement from the optical axis is
//!   directly `+fit.map_offset(du, dv)`, and the part moves with the gantry, so
//!   bringing it back onto the axis also costs `-fit.map_offset(du, dv)`.
//!
//! "Fixing" one arm to `+` would centre nothing and drive the gantry the
//! wrong way by twice the offset.

use crate::nine_point::AffineFit;

/// Physical mounting of a camera relative to the gantry — determines the sign of
/// image-offset-to-gantry-move translation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CameraMounting {
    /// Mounted on the moving gantry looking down at a stationary PCB / feeder (`TopMark`).
    GantryMountedTop,
    /// Fixed to the machine bed looking up at a moving nozzle (`BottomComponent`).
    BedMountedBottom,
}

/// Compute the gantry delta `(dx_mm, dy_mm)` needed to bring a feature seen at pixel
/// `(clicked_u, clicked_v)` directly under the camera's optical centre `(center_u, center_v)`.
///
/// Uses the validated 6-parameter [`AffineFit`] from `nine_point.rs` (preserving camera
/// mount rotation rather than collapsing to a scalar scale).
#[must_use]
pub fn click_to_center_gantry_delta(
    fit: &AffineFit,
    mounting: CameraMounting,
    center_px: (f64, f64),
    clicked_px: (f64, f64),
) -> Option<(f64, f64)> {
    let du = clicked_px.0 - center_px.0;
    let dv = clicked_px.1 - center_px.1;
    if !du.is_finite() || !dv.is_finite() {
        return None;
    }
    let (mx, my) = fit.map_offset(du, dv);
    if !mx.is_finite() || !my.is_finite() {
        return None;
    }
    match mounting {
        // On a gantry-mounted camera, stepping gantry by +dG shifts a stationary target
        // in the same direction as the 9-point fit recorded; centring therefore subtracts it.
        CameraMounting::GantryMountedTop => Some((-mx, -my)),
        // On a fixed bed camera, the part moves with the gantry, so shifting the part back
        // to the optical axis reverses the observed offset as well.
        CameraMounting::BedMountedBottom => Some((-mx, -my)),
    }
}

/// Convert a physical feature coordinate (where `TopMark` is centred at `top_cam_xy`) to
/// the exact gantry coordinate that places Nozzle `head_id` over that same physical point:
/// `G_nozzle = G_top_cam + offset`.
#[must_use]
pub fn top_cam_to_nozzle_gantry_xy(
    top_cam_xy: (f64, f64),
    nozzle_offset_mm: (f64, f64),
) -> (f64, f64) {
    (top_cam_xy.0 + nozzle_offset_mm.0, top_cam_xy.1 + nozzle_offset_mm.1)
}

/// Inverse of [`top_cam_to_nozzle_gantry_xy`]: given where Nozzle `i` stamped or placed
/// at `nozzle_gantry_xy`, compute where to move the gantry so `TopMark` inspects that exact spot.
#[must_use]
pub fn nozzle_to_top_cam_gantry_xy(
    nozzle_gantry_xy: (f64, f64),
    nozzle_offset_mm: (f64, f64),
) -> (f64, f64) {
    (nozzle_gantry_xy.0 - nozzle_offset_mm.0, nozzle_gantry_xy.1 - nozzle_offset_mm.1)
}

/// Output of a stamp calibration calculation for one head.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StampOffsetSolution {
    /// Gantry coordinate at which `TopMark` is centred directly over the stamp dot.
    pub top_cam_over_stamp_xy: (f64, f64),
    /// Resulting offset `G_stamp - G_top_cam_over_stamp`, millimetres.
    pub offset_mm: (f64, f64),
    /// Distance the camera had to shift from its initial viewing stop to centre the dot, µm.
    pub correction_mag_um: f64,
}

/// Solve `TopMark -> Nozzle[i]` offset from a stamp test:
/// 1. Nozzle `i` stamped a dot on tape/paste while the gantry was at `stamp_gantry_xy`.
/// 2. Gantry moved to `view_gantry_xy` so `TopMark` imaged the stamp dot.
/// 3. Sub-pixel circle detection (or manual click) found the dot at `detected_px`.
#[must_use]
pub fn solve_stamp_offset(
    top_fit: &AffineFit,
    optical_center_px: (f64, f64),
    stamp_gantry_xy: (f64, f64),
    view_gantry_xy: (f64, f64),
    detected_px: (f64, f64),
) -> Option<StampOffsetSolution> {
    let (delta_x, delta_y) = click_to_center_gantry_delta(
        top_fit,
        CameraMounting::GantryMountedTop,
        optical_center_px,
        detected_px,
    )?;
    let cam_over_stamp = (view_gantry_xy.0 + delta_x, view_gantry_xy.1 + delta_y);
    let offset = (stamp_gantry_xy.0 - cam_over_stamp.0, stamp_gantry_xy.1 - cam_over_stamp.1);
    let correction_mag_um = delta_x.hypot(delta_y) * 1000.0;
    Some(StampOffsetSolution {
        top_cam_over_stamp_xy: cam_over_stamp,
        offset_mm: offset,
        correction_mag_um,
    })
}

/// Derive a provisional `TopMark -> Nozzle[i]` offset from a stamp-verified reference head
/// (typically head 1) plus the two heads' measured centres over the fixed `BottomComponent`
/// camera: `offset_i = offset_ref + (G_bot_i - G_bot_ref)`.
///
/// Per Axiom A6, callers must store this as `DerivedFromBottom` (`validated = false`) until
/// confirmed with a direct stamp check.
#[must_use]
pub fn derive_head_offset_from_bottom(
    ref_offset_mm: (f64, f64),
    ref_bottom_gantry_xy: (f64, f64),
    target_bottom_gantry_xy: (f64, f64),
) -> (f64, f64) {
    let dx_comb = target_bottom_gantry_xy.0 - ref_bottom_gantry_xy.0;
    let dy_comb = target_bottom_gantry_xy.1 - ref_bottom_gantry_xy.1;
    (ref_offset_mm.0 + dx_comb, ref_offset_mm.1 + dy_comb)
}

/// Why an automatic feeder nudge was refused.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum NudgeRefusal {
    /// Non-finite input coordinate or angle.
    NonFiniteInput,
    /// Measured offset exceeds `max_single_nudge_mm` (likely bad vision match or shifted tape).
    ExceedsSafetyBound {
        /// Requested nudge magnitude, mm.
        magnitude_mm: f64,
        /// Configured ceiling, mm.
        bound_mm: f64,
    },
}

/// Result of computing a guarded feeder XY nudge from a bottom-camera test-pick proof.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FeederNudge {
    /// Delta to add to the feeder's stored `pick_x_mm` / `pick_y_mm`, mm.
    pub delta_xy_mm: (f64, f64),
    /// Updated authoritative feeder pick coordinate, mm.
    pub new_pick_xy_mm: (f64, f64),
    /// Total nudge magnitude, micrometres.
    pub magnitude_um: f64,
}

/// Translate a bottom-camera part offset `(part_offset_x_mm, part_offset_y_mm)` measured at
/// `inspect_angle_deg` back into the feeder pick frame (`pick_angle_deg`) and apply a hard
/// safety bound (`max_single_nudge_mm`, e.g. `0.5 mm`) so a false detection can never jump
/// a feeder coordinate.
///
/// # Errors
/// [`NudgeRefusal`] if inputs are non-finite or the nudge exceeds `max_single_nudge_mm`.
pub fn compute_feeder_nudge(
    current_pick_xy_mm: (f64, f64),
    bottom_part_offset_mm: (f64, f64),
    pick_angle_deg: f64,
    inspect_angle_deg: f64,
    max_single_nudge_mm: f64,
) -> Result<FeederNudge, NudgeRefusal> {
    if ![
        current_pick_xy_mm.0,
        current_pick_xy_mm.1,
        bottom_part_offset_mm.0,
        bottom_part_offset_mm.1,
        pick_angle_deg,
        inspect_angle_deg,
        max_single_nudge_mm,
    ]
    .iter()
    .all(|v| v.is_finite())
        || max_single_nudge_mm <= 0.0
    {
        return Err(NudgeRefusal::NonFiniteInput);
    }

    // Rotate the measured part offset back from inspection orientation to pick orientation.
    let dtheta = (pick_angle_deg - inspect_angle_deg).to_radians();
    let (c, s) = (dtheta.cos(), dtheta.sin());
    let dx = bottom_part_offset_mm.0 * c - bottom_part_offset_mm.1 * s;
    let dy = bottom_part_offset_mm.0 * s + bottom_part_offset_mm.1 * c;

    let mag = dx.hypot(dy);
    if mag > max_single_nudge_mm {
        return Err(NudgeRefusal::ExceedsSafetyBound {
            magnitude_mm: mag,
            bound_mm: max_single_nudge_mm,
        });
    }

    Ok(FeederNudge {
        delta_xy_mm: (dx, dy),
        new_pick_xy_mm: (current_pick_xy_mm.0 + dx, current_pick_xy_mm.1 + dy),
        magnitude_um: mag * 1000.0,
    })
}

/// Overlay geometry sent to the Admin Teach web UI for Dry-Verify on PCB pads.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PadVerifyOverlay {
    /// Expected component centre in `TopMark` image pixels.
    pub center_px: (f64, f64),
    /// Component body width in `TopMark` pixels.
    pub width_px: f64,
    /// Component body height in `TopMark` pixels.
    pub height_px: f64,
    /// Total placement angle (CAD rotation + board fiducial rotation + trim), degrees.
    pub angle_deg: f64,
}

/// Project a component's physical dimensions (mm) into `TopMark` pixel dimensions for live
/// Dry-Verify pad inspection when `TopMark` is parked over the target pad.
#[must_use]
pub fn build_pad_verify_overlay(
    top_fit: &AffineFit,
    optical_center_px: (f64, f64),
    part_width_mm: f64,
    part_height_mm: f64,
    total_angle_deg: f64,
) -> Option<PadVerifyOverlay> {
    let (su, sv) = top_fit.scales_mm_per_px();
    if su <= 1e-9 || sv <= 1e-9 || part_width_mm <= 0.0 || part_height_mm <= 0.0 {
        return None;
    }
    Some(PadVerifyOverlay {
        center_px: optical_center_px,
        width_px: part_width_mm / su,
        height_px: part_height_mm / sv,
        angle_deg: total_angle_deg - top_fit.rotation_deg(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn axis_aligned_fit(mm_per_px: f64) -> AffineFit {
        AffineFit { a: mm_per_px, b: 0.0, c: 0.0, d: 0.0, e: mm_per_px, f: 0.0 }
    }

    #[test]
    fn stamp_offset_round_trips_top_cam_and_nozzle_coordinates() {
        let fit = axis_aligned_fit(0.016); // ~Mark.tup scale
        let stamp_xy = (-200.0, -150.0);
        // True offset is (+45.20, -12.40): camera over stamp is (-245.20, -137.60).
        // Suppose operator parked camera 0.32 mm off (+20 px in u, -10 px in v).
        let view_xy = (-244.88, -137.76);
        let center = (1536.0, 1024.0);
        let detected = (1556.0, 1014.0);

        let sol = solve_stamp_offset(&fit, center, stamp_xy, view_xy, detected).unwrap();
        assert!((sol.offset_mm.0 - 45.20).abs() < 1e-6);
        assert!((sol.offset_mm.1 - (-12.40)).abs() < 1e-6);

        let back_nozzle = top_cam_to_nozzle_gantry_xy(sol.top_cam_over_stamp_xy, sol.offset_mm);
        assert!((back_nozzle.0 - stamp_xy.0).abs() < 1e-6);
        assert!((back_nozzle.1 - stamp_xy.1).abs() < 1e-6);
    }

    #[test]
    fn derived_head_offset_tracks_bottom_camera_comb_spacing() {
        let off1 = (45.20, -12.40);
        let bot1 = (-149.64, -351.36);
        let bot2 = (-171.99, -351.31);
        let off2 = derive_head_offset_from_bottom(off1, bot1, bot2);
        assert!((off2.0 - (45.20 - 22.35)).abs() < 1e-6);
        assert!((off2.1 - (-12.40 + 0.05)).abs() < 1e-6);
    }

    #[test]
    fn feeder_nudge_rotates_and_enforces_safety_bound() {
        // Part seen +0.04 mm in X at 90 deg inspect angle while picked at 0 deg ->
        // rotating back by -90 deg gives (0.0, -0.04) mm.
        let n = compute_feeder_nudge((-334.89, -403.73), (0.04, 0.0), 0.0, 90.0, 0.50).unwrap();
        assert!(n.delta_xy_mm.0.abs() < 1e-9);
        assert!((n.delta_xy_mm.1 - (-0.04)).abs() < 1e-9);
        assert!((n.magnitude_um - 40.0).abs() < 1e-6);

        // Huge bogus offset (2.5 mm) must be refused rather than corrupting feeder coordinates.
        let err = compute_feeder_nudge((-334.89, -403.73), (2.5, 0.0), 0.0, 0.0, 0.50).unwrap_err();
        assert!(matches!(err, NudgeRefusal::ExceedsSafetyBound { .. }));
    }
}
