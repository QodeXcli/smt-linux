//! Safe, owned 8-bit monochrome frame buffer and camera control seams.
//!
//! Both physical cameras on this machine (`MV-CB060-10GM-S-W` and `MV-CU013-A0UM`) are
//! monochrome sensors (`docs/camera-integration.md`). Operating directly on `Mono8` in
//! pure Rust keeps `smt-vision` compliant with the workspace's `unsafe_code = "forbid"`
//! and `indexing_slicing = "warn"` lints with no OpenCV dependency.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use crate::camera::{CameraError, CameraId, FrameHandle};
use smt_contract::time::TimePoint;

/// Confirmed physical serial numbers (`docs/camera-integration.md`).
/// Match by serial in FFI, never by enumeration index.
pub const TOP_MARK_SERIAL: &str = "DA6699970";
/// Confirmed physical serial number for the USB3 fly-vision camera.
pub const BOTTOM_COMPONENT_SERIAL: &str = "DA5607758";

/// Rectangular region of interest inside a [`GrayFrame`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Roi {
    /// Left column, pixels.
    pub x: u32,
    /// Top row, pixels.
    pub y: u32,
    /// Width, pixels.
    pub width: u32,
    /// Height, pixels.
    pub height: u32,
}

/// Owned 8-bit monochrome image paired with its [`FrameHandle`] metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GrayFrame {
    /// Acquisition metadata (camera id, monotonic frame id, trigger/ready timestamps).
    pub handle: FrameHandle,
    pixels: Vec<u8>,
}

impl GrayFrame {
    /// Construct a validated monochrome frame. Returns `None` if `pixels.len()` does not
    /// equal `width * height` or if either dimension is zero.
    #[must_use]
    pub fn new(handle: FrameHandle, pixels: Vec<u8>) -> Option<Self> {
        let expected = usize::try_from(handle.width_px)
            .ok()?
            .checked_mul(usize::try_from(handle.height_px).ok()?)?;
        if expected == 0 || pixels.len() != expected {
            return None;
        }
        Some(Self { handle, pixels })
    }

    /// Image width in pixels.
    #[must_use]
    pub const fn width(&self) -> u32 {
        self.handle.width_px
    }

    /// Image height in pixels.
    #[must_use]
    pub const fn height(&self) -> u32 {
        self.handle.height_px
    }

    /// Raw row-major `Mono8` pixels.
    #[must_use]
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    /// Bounds-checked pixel lookup (no slice indexing).
    #[must_use]
    pub fn pixel(&self, x: u32, y: u32) -> Option<u8> {
        if x >= self.handle.width_px || y >= self.handle.height_px {
            return None;
        }
        let idx = usize::try_from(y)
            .ok()?
            .checked_mul(usize::try_from(self.handle.width_px).ok()?)?
            .checked_add(usize::try_from(x).ok()?)?;
        self.pixels.get(idx).copied()
    }

    /// Bilinear intensity sample at fractional pixel coordinates `(x, y)`.
    #[must_use]
    pub fn sample_bilinear(&self, x: f64, y: f64) -> Option<f64> {
        if !x.is_finite() || !y.is_finite() || x < 0.0 || y < 0.0 {
            return None;
        }
        let w = f64::from(self.handle.width_px);
        let h = f64::from(self.handle.height_px);
        if x >= w - 1.000_1 || y >= h - 1.000_1 {
            return None;
        }
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        let x0 = x.floor() as u32;
        #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
        let y0 = y.floor() as u32;
        let dx = x - f64::from(x0);
        let dy = y - f64::from(y0);

        let p00 = f64::from(self.pixel(x0, y0)?);
        let p10 = f64::from(self.pixel(x0.checked_add(1)?, y0)?);
        let p01 = f64::from(self.pixel(x0, y0.checked_add(1)?)?);
        let p11 = f64::from(self.pixel(x0.checked_add(1)?, y0.checked_add(1)?)?);

        let top = p00 + dx * (p10 - p00);
        let bot = p01 + dx * (p11 - p01);
        Some(top + dy * (bot - top))
    }

    /// Clamp an optional [`Roi`] to the frame bounds, returning `(x0, y0, x1, y1)`
    /// half-open coordinates, or `None` if the resulting region is too small.
    #[must_use]
    pub fn clip_roi(&self, roi: Option<Roi>) -> Option<(u32, u32, u32, u32)> {
        let w = self.handle.width_px;
        let h = self.handle.height_px;
        let (x0, y0, x1, y1) = match roi {
            Some(r) => {
                let x0 = r.x.min(w);
                let y0 = r.y.min(h);
                let x1 = r.x.saturating_add(r.width).min(w);
                let y1 = r.y.saturating_add(r.height).min(h);
                (x0, y0, x1, y1)
            }
            None => (0, 0, w, h),
        };
        if x1.saturating_sub(x0) < 5 || y1.saturating_sub(y0) < 5 {
            return None;
        }
        Some((x0, y0, x1, y1))
    }
}

/// Cooperative cancellation token shared with operator stop / E-stop monitoring.
///
/// ⚠ **Safety residual:** this is a software stop signal only. On this machine the
/// hardware E-stop is single-channel, unmonitored, unguarded, and requires a person's
/// hand (`smt_contract::safety_state::SafetyResidual::AS_BUILT`).
#[derive(Debug, Clone, Default)]
pub struct CancelToken {
    flag: Arc<AtomicBool>,
}

impl CancelToken {
    /// Create a fresh, uncancelled token.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Request immediate cancellation of in-flight vision/focus operations.
    pub fn cancel(&self) {
        self.flag.store(true, Ordering::SeqCst);
    }

    /// Whether cancellation has been requested.
    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
}

/// Camera interface exposing GenICam exposure/gain controls and fresh `Mono8` grabs.
///
/// Implementations must disable `ExposureAuto` and `GainAuto` on open and discard
/// buffered frames when `discard_stale > 0` so focus/exposure loops never score a stale
/// frame from a previous Z step or exposure setting.
pub trait PixelCamera: Send {
    /// Which physical camera this driver represents.
    fn id(&self) -> CameraId;

    /// Set manual exposure time in microseconds (`ExposureTime` GenICam node).
    ///
    /// # Errors
    /// [`CameraError`] if the camera rejects the value or is not connected.
    fn set_exposure_us(&mut self, exposure_us: f64) -> Result<(), CameraError>;

    /// Set manual analogue/digital gain in dB (`Gain` GenICam node).
    ///
    /// # Errors
    /// [`CameraError`] if the camera rejects the value or is not connected.
    fn set_gain_db(&mut self, gain_db: f64) -> Result<(), CameraError>;

    /// Discard `discard_stale` buffered frames (or clear the SDK ring buffer), then
    /// trigger and grab one fresh [`GrayFrame`] stamped with `now`.
    ///
    /// # Errors
    /// [`CameraError`] on timeout, disconnection, or SDK failure.
    fn grab_fresh_frame(
        &mut self,
        discard_stale: usize,
        now: TimePoint,
    ) -> Result<GrayFrame, CameraError>;
}

/// Hardware LED control seam matching the actual two-board wiring:
/// - `CameraId::TopMark` → Head board `:2000` (`1025q` / `1025k`)
/// - `CameraId::BottomComponent` → Gantry board `:1000` (`10190q` / `10190k`)
pub trait CameraLightControl: Send {
    /// Switch the camera's LED ring on or off.
    ///
    /// # Errors
    /// Error message if the UDP datagram could not be transmitted cleanly.
    fn set_light(&mut self, camera: CameraId, on: bool) -> Result<(), String>;
}

/// Step-based Z focus axis seam for a single nozzle lift on the head board (`Z1..Z12`).
///
/// ⚠ **Steps, not millimetres (Axiom A6).** The head board's Z scale (`50<scale>p`) is
/// unvalidated legacy configuration (`CLAUDE.md`, `smt_link::udp::encode_head`). Expressing
/// autofocus in motor steps matches both the wire protocol (`00<steps><A..N>`) and
/// `nozzle-calibration.json` (`focus_z_steps`) without inventing an unmeasured mm scale.
pub trait StepFocusAxis: Send {
    /// Inclusive safe travel limits in motor steps `(min_steps, max_steps)`.
    ///
    /// ⚠ Neither STM32 controller enforces travel limits; this host bound is the only
    /// software protection against driving a nozzle into the camera or board.
    fn soft_limits_steps(&self) -> (i64, i64);

    /// Mechanical backlash compensation margin in motor steps (applied as an overshoot
    /// followed by a unidirectional approach in the scan direction).
    fn backlash_margin_steps(&self) -> i64;

    /// Command an absolute step position on this axis and block until settled.
    ///
    /// # Errors
    /// Describes a limit violation, link I/O error, or timeout.
    fn move_to_step_and_settle(&mut self, target_step: i64) -> Result<(), String>;

    /// Issue a best-effort software stop immediately on cancellation.
    fn stop_now(&mut self);
}
