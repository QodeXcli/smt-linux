//! Calibration module.
//!
//! Provides CameraCalibration for the alignment pipeline and nine-point calibration.

pub mod nine_point;
pub mod residual;

pub use nine_point::{NinePointCalibration, CalibrationError};
pub use residual::ResidualCheck;

/// Image-to-machine calibration for one camera.
///
/// Restored so pipeline.rs and nine_point.rs can compile.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CameraCalibration {
    /// Millimetres per pixel.
    pub mm_per_px: f64,
    /// Whether the scale has been confirmed against a known target.
    pub scale_validated: bool,
    /// Sign of image-x to machine-x mapping (+1 or -1).
    pub x_sign: f64,
    /// Sign of image-y to machine-y mapping.
    pub y_sign: f64,
}

impl CameraCalibration {
    /// A provisional calibration from a scale, marked unvalidated.
    #[must_use]
    pub fn provisional(mm_per_px: f64) -> Self {
        Self {
            mm_per_px,
            scale_validated: false,
            x_sign: 1.0,
            y_sign: 1.0,
        }
    }

    /// Convert a pixel offset to a millimetre offset.
    #[must_use]
    pub fn px_offset_to_mm(&self, dx_px: f64, dy_px: f64) -> (f64, f64) {
        (
            dx_px * self.mm_per_px * self.x_sign,
            dy_px * self.mm_per_px * self.y_sign,
        )
    }

    /// Whether corrections from this calibration may drive motion.
    #[must_use]
    pub fn is_authoritative(&self) -> bool {
        self.scale_validated
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provisional_is_not_authoritative() {
        let cal = CameraCalibration::provisional(6.4);
        assert!(!cal.is_authoritative());
        assert_eq!(cal.px_offset_to_mm(10.0, -5.0), (64.0, -32.0));
    }
}
