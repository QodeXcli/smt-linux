//! # The binding: `smt_ui::FrameSource` over Hikvision's `MvCameraControl`
//!
//! The operator console (`smt-ui`) was built with two camera panes and an explicit seam
//! where a real camera would arrive. This crate is that camera, and it is the **second**
//! of the two crates in this workspace permitted to contain `unsafe` — the workspace sets
//! `unsafe_code = "forbid"` and this crate's `Cargo.toml` reproduces every other
//! workspace lint while overriding that one, so a reviewer auditing the FFI has exactly
//! two directories to read.
//!
//! | module | holds |
//! |---|---|
//! | `raw` | the fourteen `extern` declarations, each with its line in `MvCameraControl.h` |
//! | `types` | the structs that cross the boundary, each with its line in `CameraParams.h` |
//! | [`pixel`] | `MvGvspPixelType` arithmetic — no `unsafe`, tested on every host |
//! | [`device`] | what an enumerated camera is, and **which pane it may be bound to** |
//! | [`error`] | what a return code means, and what a failure means for the machine |
//! | `camera` | the safe wrapper: enumerate, open, stream, encode a JPEG |
//! | `source` | the [`smt_ui::camera_feed::FrameSource`] impl the console consumes |
//!
//! ## ✓ What the owner closed on 2026-10-05, in two steps — the same shape as the ZMC
//!
//! `docs/hikvision-sdk-findings.md` recorded the blocker against the first files that
//! arrived: `libMvCameraControl.so.4.8.2.1` exports **all 308** entry points this project
//! needs and carries **no type information at all** (stripped, nothing mangled), and it
//! is Linux where the machine runs Windows. The `.NET` wrappers that came with it are
//! excluded by `CLAUDE.md`'s *Adaptations* rule — bind the native C SDK, not
//! `MvCameraControl.Net.dll`. Under `docs/MOTION-CONTROLLER-SELECTION.md` §14 — *"the
//! headers, or nothing"* — no binding could be written.
//!
//! | blocker | closed by |
//! |---|---|
//! | no signatures | **`MvCameraControl.h`** (3554 lines, `extern "C"` at line 62) |
//! | no struct layouts | **`CameraParams.h`** + `PixelType.h` — `MV_FRAME_OUT`, `MV_CC_DEVICE_INFO_LIST`, `MV_SAVE_IMAGE_PARAM_EX3`, `MvGvspPixelType` |
//! | no error meanings | **`MvErrorDefine.h`** — the ~90 codes [`error::describe_code`] reports from |
//!
//! ✓ So §14's rule is satisfied as written rather than approximated: every declaration
//! and every field carries its header line number, and the struct sizes are checked by
//! arithmetic over the header rather than against whatever the compiler produced.
//!
//! ✓✓ **No import library is needed.** `raw` links with `kind = "raw-dylib"`, which
//! builds the import table from the declarations themselves, so the Windows x64
//! `MvCameraControl.lib` this project asked the owner for turns out to be unnecessary —
//! the `MvCameraControl.dll` the MVS installer already put on the machine is enough.
//!
//! ✓✓ **No image-encoder dependency either.** `MV_CC_SaveImageEx3` encodes into a
//! caller-owned buffer, and the SDK's encoder already knows every Bayer and packed-colour
//! format its own cameras produce. A pure-Rust JPEG encoder would have had to be taught
//! them.
//!
//! ## ⚠⚠ Safety
//!
//! `SafetyResidual::AS_BUILT` is unchanged by this crate: **single-channel safety wiring,
//! no external device monitoring, no guard interlock**, and **the E-stop needs a person**
//! — nothing stops this machine automatically except software that may itself have
//! failed. A camera adds no safety function and takes none away.
//!
//! What it does add is an input to `smt_vision::pipeline::align`, whose correction shifts
//! where a part is placed on a real gantry, and no safety function catches a wrong shift.
//! Three refusals in this crate exist for that and must not be relaxed for tidiness:
//!
//! - a frame with lost packets is **discarded**, not shown ([`error::MvsError::FrameIncomplete`]);
//! - a pane is bound to a **serial number**, never to enumeration order
//!   ([`device::CameraBinding`]) — the two cameras point in opposite directions, and
//!   swapped they would invert every correction with nothing downstream to refuse it;
//! - a pane whose stream fails reports **why**, instead of holding its last frame
//!   (`source::MvsSource::status`, Windows only).
//!
//! A correction also stays non-authoritative while the per-camera pixel scale is
//! unvalidated — which it is on this machine, because the migration recovered three
//! scales for two cameras with no stated mapping. This crate cannot bypass that.
//!
//! See `docs/hikvision-sdk-findings.md` and `docs/operator-console.md`.

pub mod device;
pub mod error;
pub mod pixel;

/// The structs that cross the boundary.
///
/// ✓ Deliberately **not** gated to Windows, unlike `raw`: a layout needs no library to
/// link against, and these are the layouts a wrong offset would corrupt a read through.
/// Keeping them unconditional is what lets the size and alignment checks in `types`
/// actually run on this workspace's Linux CI instead of only on the machine.
pub mod types;

/// The fourteen `extern` declarations. Present only where there is a library to link
/// against: 64-bit Windows.
#[cfg(all(windows, target_pointer_width = "64"))]
pub mod raw;

#[cfg(all(windows, target_pointer_width = "64"))]
pub mod camera;
#[cfg(all(windows, target_pointer_width = "64"))]
pub mod source;

#[cfg(not(all(windows, target_pointer_width = "64")))]
mod stub;

#[cfg(all(windows, target_pointer_width = "64"))]
pub use camera::{enumerate, sdk_version, MvsCamera};
#[cfg(all(windows, target_pointer_width = "64"))]
pub use source::{panes, MvsSource};

#[cfg(not(all(windows, target_pointer_width = "64")))]
pub use stub::{enumerate, panes, sdk_version};

pub use device::{CameraBinding, MvsDevice, Pane};
pub use error::MvsError;

/// A 32-bit Windows build cannot work, for the same two reasons `smt-zmc-ffi` refuses
/// one: `MvCameraControl.h` declares every function `__stdcall`, which `raw`'s
/// `extern "C"` is only equivalent to on x86-64, and `docs/SAFETY-RESIDUALS.md`
/// (2026-10-05, third) records why a 32-bit host is rejected outright — this project's
/// stop path, the ZMC binding and these 64-bit vision libraries share one process.
#[cfg(all(windows, not(target_pointer_width = "64")))]
compile_error!(
    "smt-mvs-ffi targets 64-bit Windows: build for x86_64-pc-windows-msvc. \
     A 32-bit host would need `extern \"stdcall\"` declarations and a 32-bit MVS runtime."
);
