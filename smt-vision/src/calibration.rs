//! Pixel-to-millimetre calibration, and the honest gap in it.
//!
//! The migration recovered three pixel scales (1.5 / 6.4 / 14.4 mm/px) and the optical
//! centre (-295.04, -315.55 mm), but **which scale belongs to which camera is an open
//! gap** — three scales, two cameras, no stated mapping (see the migration plan). So a
//! calibration here carries a `scale_validated` flag: until a target of known size has
//! been imaged on each camera to confirm the scale, any millimetre correction derived
//! from it is **not authoritative**, and the pipeline says so rather than applying a
//! correction computed from an unconfirmed scale.

/// The image→machine calibration for one camera.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CameraCalibration {
    /// Millimetres per pixel. From the migrated scales — but see `scale_validated`.
    pub mm_per_px: f64,
    /// Whether the scale has been confirmed for this camera against a known target.
    /// `false` while the scale-to-camera mapping is the open gap it is today.
    pub scale_validated: bool,
    /// Sign of the image-x → machine-x mapping (+1 or -1). The image may be mirrored or
    /// rotated relative to machine axes; this and `y_sign` capture the axis flips. Their
    /// correctness is part of what a calibration run must confirm.
    pub x_sign: f64,
    /// Sign of the image-y → machine-y mapping.
    pub y_sign: f64,
}

impl CameraCalibration {
    /// A provisional calibration from a migrated scale, marked unvalidated.
    #[must_use]
    pub fn provisional(mm_per_px: f64) -> Self {
        CameraCalibration { mm_per_px, scale_validated: false, x_sign: 1.0, y_sign: 1.0 }
    }

    /// Convert a pixel offset to a millimetre offset in machine coordinates.
    #[must_use]
    pub fn px_offset_to_mm(&self, dx_px: f64, dy_px: f64) -> (f64, f64) {
        (dx_px * self.mm_per_px * self.x_sign, dy_px * self.mm_per_px * self.y_sign)
    }

    /// Whether corrections derived from this calibration may drive motion. False while
    /// the scale is unvalidated — the same discipline as the serial link's authoritative
    /// framing: a value computed from an unconfirmed basis is for observation, not motion.
    #[must_use]
    pub fn is_authoritative(&self) -> bool {
        self.scale_validated
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_provisional_calibration_is_not_authoritative() {
        let cal = CameraCalibration::provisional(6.4);
        assert!(!cal.is_authoritative());
        // The scale still converts, for observation.
        assert_eq!(cal.px_offset_to_mm(10.0, -5.0), (64.0, -32.0));
    }

    #[test]
    fn axis_signs_apply() {
        let mut cal = CameraCalibration::provisional(1.0);
        cal.y_sign = -1.0;
        assert_eq!(cal.px_offset_to_mm(3.0, 4.0), (3.0, -4.0));
    }
}
