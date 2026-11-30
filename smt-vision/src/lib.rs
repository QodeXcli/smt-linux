//! # smt-vision
//!
//! The vision pipeline: camera acquisition plus Halcon shape matching, composed into the
//! `PerceptionProof` the runtime contract consumes and the `Correction` / `VisionRecord`
//! the evidence archive records.
//!
//! Like every other subsystem here, the hardware is behind traits so the pipeline is
//! host-testable with no camera and no Halcon licence. [`camera::Camera`] and
//! [`matcher::ShapeMatcher`] are the seams; a mock drives them in tests, and the real
//! bindings — the native Hikvision MVS C SDK and the Halcon C interface, per `CLAUDE.md`,
//! *not* the legacy `.NET` wrappers — live in the quarantined crates `smt-vision-ffi`
//! (MVS cameras) and `smt-zmc-ffi` (ZMC303X motion), wired only via `smt-app`
//! `--features mvs-ffi,zmc-ffi`. The old `ffi` module is documentation only; the
//! `hikvision-halcon-ffi` feature is a no-op marker (the Halcon matcher side is still
//! unimplemented — `subpixel` covers alignment without it).
//!
//! ## ⚠ A correction moves a real gantry
//!
//! A vision correction shifts where a part is placed on a real gantry, and no safety
//! function catches a wrong one — the E-stop stops motion, not arithmetic. The pipeline
//! is therefore conservative by construction: [`pipeline::align`]
//! marks a correction *authoritative* only when the frame is fresh, the calibration scale
//! is validated, the match confidence clears the threshold, and the correction is within
//! the constraint engine's bounds. Anything less is recorded but must not be applied —
//! the same non-authoritative discipline the serial link uses for bootstrap-framed
//! frames.
//!
//! ## The open calibration gap, and how it closes
//!
//! The migration recovered three pixel scales but not which camera each belongs to (two
//! cameras, three scales, no stated mapping). [`calibration::CameraCalibration`] carries
//! that as `scale_validated: false` until a known target confirms the scale per camera,
//! and an unvalidated scale makes every derived correction non-authoritative.
//!
//! [`nine_point`] is how it stops being unvalidated: the vendor's own nine-point
//! flight-camera routine, as a least-squares affine fit over a 3×3 matrix at known
//! machine positions. It recovers all six parameters — rotation included, which the
//! scalar model cannot represent — reports what the fit could not explain, and refuses a
//! calibration that does not fit its own data.

pub mod auto_exposure;
pub mod autofocus;
pub mod calibration;
pub mod camera;
pub mod frame;
pub mod matcher;
pub mod nine_point;
pub mod pipeline;
pub mod settings;
pub mod sprocket;
pub mod subpixel;
pub mod top_nozzle_cal;

/// SQLite schema v3 extensions for Admin Teach & Verify (offsets, placement
/// settings, board fiducial runs). Only with `sqlite-store`; see `admin_store.rs`.
#[cfg(feature = "sqlite-store")]
pub mod admin_store;

pub mod async_runtime;
pub mod ffi;

pub use calibration::CameraCalibration;
pub use camera::{Camera, CameraError, CameraId, FrameHandle};
pub use matcher::{Detection, MatchOutcome, ShapeMatcher, ShapeModel};
pub use pipeline::{align, AlignmentRequest, AlignmentResult, CorrectionBounds};
