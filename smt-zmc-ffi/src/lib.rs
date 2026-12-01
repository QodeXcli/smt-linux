//! # smt-zmc-ffi — ZMotion ZMC303X driver (quarantined FFI)
//!
//! The real motion backend for `smt-link`: [`ZmcDriver`] implements
//! [`ZmcGantryMotion`](smt_link::topology::ZmcGantryMotion) (X, Y1, Y2) over the
//! ZMotion C library (`libzmotion.so`), loaded at runtime with `dlopen`.
//!
//! ## Quarantine — read this before touching this crate
//!
//! This is one of exactly two crates in the workspace where `unsafe` is allowed
//! (the other is `smt-vision-ffi`). The workspace `unsafe_code = "forbid"`
//! deliberately does **not** apply here: speaking a vendor C API is impossible
//! without it. The quarantine rules are:
//!
//! * `unsafe` lives only in [`sys`] (raw declarations + `dlopen` symbol resolution)
//!   and at the driver boundary (handle teardown). Everything else is safe Rust,
//!   and only safe traits escape the crate.
//! * The driver commands **axes 0 and 1 only** (X, Y1). Y2 follows Y1 through the
//!   controller's FPGA `CONNECT(-1, Y1)` lock (`autorun.bas`) and is never commanded
//!   directly — but its encoder is watched: see the skew note in [`driver`].
//!
//! ## SDK presence
//!
//! The crate **compiles with no SDK installed** (the library is loaded at runtime).
//! Opening a driver without the SDK fails loudly with the exact paths searched
//! (Linux: `/usr/local/lib/libzmotion.so`, `/usr/lib/libzmotion.so`,
//! `/opt/ZMotion/lib/libzmotion.so`, or `$ZMOTION_LIB_PATH`; Windows:
//! `$ZMOTION_LIB_PATH` or bare `zmotion.dll` on `PATH`). Install the ZMotion
//! SDK on the machine host before running anything against hardware.
//!
//! ## Windows (native, no WSL)
//!
//! The host runs Windows 10 19044 LTSC, where WSL2 is impossible (the LTSC image
//! ships no `lxss.sys` / `LxssManager.dll`), so this crate also loads
//! `zmotion.dll` natively. Entry points are `extern "system"` — `__stdcall`
//! on Windows (exactly as the repo's `.ps1` `DllImport`s declare) and plain C
//! on Linux. No structs are declared, so there is no LLP64 layout risk (see the
//! audit in [`sys`]).
//!
//! ⚠ **Not verified against the real `zmotion.dll`** — it is not on this VM.
//! The host gate is the first real driver open against the controller at
//! `192.168.0.11`: a wrong calling convention would corrupt the call stack on
//! the first `ZMC_OpenEth`, so run that open with nothing else moving and watch
//! the return code, never a blind move.
//!
//! ## ⚠ This driver commands real motion
//!
//! `RAPIDSTOP` is a *software* stop over one Ethernet link — it is not the physical
//! E-stop, which remains the only stop reaching every controller unconditionally.
//! A move that does not settle, or a dual-Y skew past the limit, rapid-stops the
//! gantry and reports the fault rather than proceeding.

pub mod driver;
pub mod sys;

pub use driver::{skew, SkewBaseline, SkewMonitor, ZmcConfig, ZmcDriver, ZmcError};
pub use sys::ZMC_DEFAULT_IP;
