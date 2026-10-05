//! The four `extern` declarations, and nothing else.
//!
//! ## ✓ Where these signatures come from — the header, 2026-10-05
//!
//! `docs/MOTION-CONTROLLER-SELECTION.md` §14 sets the rule this file lives under:
//! **"Do not reconstruct signatures from `nm`. The headers, or nothing."** The reason is
//! in the failure mode: a wrong signature on the call that commands a gantry does not
//! fail cleanly, it corrupts the stack of that call.
//!
//! The owner supplied **`zmotion.h` itself** (2026-10-05, 1681 lines, `ZMCDLL 外部接口函数`,
//! GB2312-encoded; kept at `/mnt/project-files/zmotion-sdk/zmotion.h` with a UTF-8
//! transcoding beside it) together with a **64-bit** `zmotion.dll` (`4.8.6.64`,
//! `PE32+ x86-64`, md5 `73a60f37fe0ff9befd8441ed611f2313`). So §14's rule is satisfied as
//! written, not approximated: every declaration below is transcribed from the header,
//! with its line number, and checked against that binary's export table.
//!
//! The header's own typedefs, which fix every width here:
//!
//! ```c
//! typedef  void* ZMC_HANDLE;   // line 86
//! typedef unsigned int   uint32;
//! typedef signed   int   int32;
//! #define ZMC_DEFAULT_TIMEOUT   5000
//! ```
//!
//! and the whole header is wrapped in `extern "C"`, so no name is C++-mangled — which is
//! why all 229 `ZMC_*` exports in the 64-bit DLL are undecorated, and why the earlier
//! read of the 32-bit DLL could recover no types from the symbol table at all
//! (`docs/zmotion-dll-findings.md`).
//!
//! ⚠ The header writes `__stdcall` on every function. On **x86-64 Windows there is one
//! calling convention**, so `extern "C"` here is that same ABI. A 32-bit host would have
//! to honour `__stdcall` literally, which is one of several reasons this crate refuses to
//! build for one — see the crate root.
//!
//! ## Why only four
//!
//! Everything `smt_link::zmc` asks a `ZMC` to do is **one ZBasic command string and one
//! reply**, so the typed surface is a handle, two `char*` and a length. The header offers
//! hundreds of calls with `float*` and struct out-parameters; none is declared here,
//! because none is needed and each one would be a width to get right for no gain.
//!
//! See `docs/zmc-ffi.md` and `docs/zmotion-dll-findings.md`.

#![cfg(all(windows, target_pointer_width = "64"))]

use core::ffi::{c_char, c_int, c_void};

/// `typedef void* ZMC_HANDLE;` — `zmotion.h` line 86.
///
/// An opaque controller handle. [`ZMC_OpenEth`] produces one; [`ZMC_Close`] consumes it.
pub type ZmcHandle = *mut c_void;

/// `#define ZMC_DEFAULT_TIMEOUT 5000` — the header's own default reply timeout, in ms.
pub const ZMC_DEFAULT_TIMEOUT_MS: u32 = 5000;

// `kind = "raw-dylib"` builds the import table straight from these declarations, so no
// vendor `.lib` has to be present at link time — only a 64-bit `zmotion.dll` beside the
// executable at run time. The DLL is not vendored into this repository; see
// `docs/zmc-ffi.md` for where the operator puts it.
#[link(name = "zmotion", kind = "raw-dylib")]
extern "C" {
    /// Open an Ethernet connection to the controller at `ipaddr` (NUL-terminated ASCII,
    /// e.g. `192.168.0.11`). Writes the handle through `phandle`. Returns `0` (`ERR_OK`)
    /// on success.
    ///
    /// `zmotion.h` line 230:
    /// `int32 __stdcall ZMC_OpenEth(char *ipaddr, ZMC_HANDLE * phandle);`
    pub fn ZMC_OpenEth(ipaddr: *const c_char, phandle: *mut ZmcHandle) -> c_int;

    /// Close a handle opened by [`ZMC_OpenEth`]. Returns `0` on success.
    ///
    /// `zmotion.h` line 295:
    /// `int32 __stdcall ZMC_Close(ZMC_HANDLE handle);`
    pub fn ZMC_Close(handle: ZmcHandle) -> c_int;

    /// Execute one ZBasic command and copy the reply into `response` (`response_len`
    /// bytes, NUL-terminated). Returns `0` on success.
    ///
    /// The header describes it as *"直接命令接口"* — the direct-command interface,
    /// supporting array variables, motion functions and parameters, which is exactly the
    /// set `smt_link::zmc::ZmcCommand` renders.
    ///
    /// ⚠ This is the **acknowledged** call. The header also declares
    /// `ZMC_ExecuteNoAck(handle, pszCommand, uimswait)` at line 424, which returns before
    /// the controller has confirmed anything. It is **never** to be used for a stop —
    /// `docs/SAFETY-RESIDUALS.md` 2026-10-05 (third). It is not declared in this file, so
    /// it cannot be reached from this workspace.
    ///
    /// `zmotion.h` line 469:
    /// `int32 __stdcall ZMC_DirectCommand(ZMC_HANDLE handle, const char* pszCommand,
    /// char* psResponse, uint32 uiResponseLength);`
    pub fn ZMC_DirectCommand(
        handle: ZmcHandle,
        command: *const c_char,
        response: *mut c_char,
        response_len: u32,
    ) -> c_int;

    /// Set the per-call reply timeout in milliseconds. Returns `0` on success.
    ///
    /// `zmotion.h` line 303:
    /// `int32 __stdcall ZMC_SetTimeOut(ZMC_HANDLE handle, uint32 timems);`
    pub fn ZMC_SetTimeOut(handle: ZmcHandle, timems: u32) -> c_int;
}
