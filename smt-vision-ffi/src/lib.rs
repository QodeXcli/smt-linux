//! # smt-vision-ffi — Hikvision MVS camera driver (quarantined FFI)
//!
//! The real camera backend for `smt-vision`: [`MvsCamera`] implements
//! [`PixelCamera`](smt_vision::frame::PixelCamera) (and the legacy
//! [`Camera`](smt_vision::camera::Camera) trait) over the native Hikvision MVS C SDK
//! (`libMvCameraControl.so`), loaded at runtime with `dlopen`.
//!
//! ## Quarantine — read this before touching this crate
//!
//! This is one of exactly two crates in the workspace where `unsafe` is allowed
//! (the other is `smt-zmc-ffi`). The workspace `unsafe_code = "forbid"` deliberately
//! does **not** apply here: speaking a vendor C API is impossible without it. The
//! quarantine rules are:
//!
//! * `unsafe` lives only in [`sys`] (raw declarations + `dlopen` symbol resolution)
//!   and at the driver boundary (buffer copies, handle teardown). Everything else is
//!   safe Rust, and only safe traits escape the crate.
//! * Cameras are matched **by serial number only** — `DA6699970` (top mark, GigE) and
//!   `DA5607758` (bottom fly-vision, USB3). Enumeration order is never used
//!   (`docs/camera-integration.md`: order is not stable across reboots).
//! * No OpenCV, no Halcon. The matcher side is the pure-Rust `subpixel` module; Halcon
//!   shape-model bindings are a separate, unimplemented step.
//!
//! ## SDK presence
//!
//! The crate **compiles with no SDK installed** (the library is loaded at runtime).
//! Opening a camera without the SDK fails loudly with the exact paths searched
//! (Linux: `/opt/MVS/lib/64/libMvCameraControl.so` by default, or
//! `$MVS_SDK_DIR/lib/64/...`; Windows: the MVS runtime folder, or
//! `$MVS_SDK_DIR\MvCameraControl.dll`). Install the MVS SDK on the machine host
//! per `docs/camera-integration.md` before running anything against hardware.
//!
//! ## Windows (native, no WSL)
//!
//! The host runs Windows 10 19044 LTSC, where WSL2 is impossible (the LTSC image
//! ships no `lxss.sys` / `LxssManager.dll`), so this crate also loads
//! `MvCameraControl.dll` natively: search order is
//! `$MVS_SDK_DIR\MvCameraControl.dll`, then the canonical runtime
//! `C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\MvCameraControl.dll`,
//! then bare `MvCameraControl.dll` (PATH search). Entry points are
//! `extern "system"` — `__stdcall` on Windows (`MvCameraControl.h` declares
//! `__stdcall`; the official Python sample uses `ctypes.WinDLL`) and plain C
//! on Linux. The struct layouts are LLP64-clean (see the audit in [`sys`]).
//!
//! ⚠ **Not verified against the real Windows header or DLL** — neither is on this
//! VM. Before the first camera-service run on the host, run the Windows bindgen
//! gate in [`sys`] and diff the struct sizes/offsets; a 4-byte drift is
//! UB/segfault in `MV_CC_GetImageBuffer`, not a clean error.
//!
//! ## ⚠ Layout verification
//!
//! The FFI declarations in [`sys`] are hand-written from the public MVS SDK
//! documentation — the header is not present on this host, so they could not be
//! generated with `bindgen`. Before first use on the machine host, diff them against
//! the installed `MvCameraControl.h` (the `layout` test prints every size/offset).
//! A wrong layout fails **safely**: the serial does not match and the camera reports
//! "not found", never a wrong camera.

pub mod driver;
pub mod sys;

pub use driver::{MvsCamera, MvsError};
