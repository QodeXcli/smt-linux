//! # The binding: `smt_link::zmc::ZmcConsole` over Zmotion's `zmotion.dll`
//!
//! `smt_link::zmc` is written against a one-method trait on purpose: everything this
//! project asks a `ZMC304X-1` to do is one ZBasic command string and one reply. This
//! crate is that trait's real backend, and it is the **only** crate in this workspace
//! permitted to contain `unsafe` — the workspace sets `unsafe_code = "forbid"` and this
//! crate's `Cargo.toml` reproduces every other workspace lint while overriding that one,
//! so a reviewer auditing the FFI has exactly one directory to read.
//!
//! | module | holds |
//! |---|---|
//! | `raw` | the four `extern` declarations, each with its line in `zmotion.h` |
//! | [`error`] | what a vendor error code means, and what a failure means for the machine |
//! | [`ZmcLiveConsole`] | the safe wrapper and the [`smt_link::zmc::ZmcConsole`] impl |
//!
//! ## ✓ What the owner closed on 2026-10-05, in two steps
//!
//! `docs/zmotion-dll-findings.md` recorded two blockers against the first `zmotion.dll`
//! that arrived: it was **32-bit**, and it carried **no type information at all** (232
//! exports, zero C++-mangled, zero `__stdcall` `@N` decoration, no `.pdb`). Under
//! `docs/MOTION-CONTROLLER-SELECTION.md` §14 — *"the headers, or nothing"* — no binding
//! could be written.
//!
//! | blocker | closed by |
//! |---|---|
//! | 32-bit only | a **64-bit** `zmotion.dll` (`4.8.6.64`, `PE32+ x86-64`, 229 `ZMC_*` exports, all undecorated) |
//! | no signatures | **`zmotion.h` itself** — 1681 lines, `extern "C"`, `typedef void* ZMC_HANDLE`, every width fixed by the header's own typedefs |
//!
//! ✓ §14's rule is therefore satisfied as written rather than approximated. `raw`
//! carries each declaration with its header line number. The header is kept at
//! `/mnt/project-files/zmotion-sdk/zmotion.h`, with a UTF-8 transcoding of its GB2312
//! comments beside it; it is not vendored into this repository.
//!
//! ⚠ The DLL is not vendored either. The operator puts a 64-bit `zmotion.dll` beside the
//! executable; see `docs/zmc-ffi.md`.
//!
//! ## ⚠⚠ Safety
//!
//! Single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person**. `SafetyResidual::AS_BUILT` is unchanged by this crate,
//! which adds a way to *send* motion and no way to make it safer. A console is a socket,
//! not an authorisation: live motion is gated by `smt_link::zmc::gantry::LivePermit`,
//! which reports every unmet precondition and has no `force`.

pub mod error;

/// The four `extern` declarations. Present only where there is a library to link
/// against: 64-bit Windows.
#[cfg(all(windows, target_pointer_width = "64"))]
pub mod raw;

#[cfg(all(windows, target_pointer_width = "64"))]
mod console;
#[cfg(not(all(windows, target_pointer_width = "64")))]
mod stub;

#[cfg(all(windows, target_pointer_width = "64"))]
pub use console::ZmcLiveConsole;
#[cfg(not(all(windows, target_pointer_width = "64")))]
pub use stub::ZmcLiveConsole;

pub use error::{describe_code, ZmcLinkError};

/// The address this project's `ZMC304X-1` answered on, read by a local session on
/// 2026-10-05 (firmware `4.4000`, `ATYPE 7 7 7 7`, `UNITS 1`).
///
/// ⚠ A default, not a fact about every installation. The Windows NIC needs
/// `192.168.0.100` for this subnet, alongside `192.168.1.106` for the vendor gantry board
/// and `192.168.2.106` for the head board.
pub const DEFAULT_ZMC_ADDRESS: &str = "192.168.0.11";

/// A 32-bit Windows build cannot work: `zmotion.h` declares every function `__stdcall`,
/// which `raw`'s `extern "C"` is only equivalent to on x86-64, and
/// `docs/SAFETY-RESIDUALS.md` (2026-10-05, third) records why a 32-bit host is rejected
/// outright — `CLAUDE.md` commits this project to 64-bit Hikvision and Halcon libraries
/// in the same process as the stop path. Refuse at compile time rather than link against
/// the wrong ABI.
#[cfg(all(windows, not(target_pointer_width = "64")))]
compile_error!(
    "smt-zmc-ffi targets 64-bit Windows: build for x86_64-pc-windows-msvc. \
     A 32-bit host would need `extern \"stdcall\"` declarations and a 32-bit zmotion.dll."
);
