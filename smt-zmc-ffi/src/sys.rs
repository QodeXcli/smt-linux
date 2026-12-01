//! Raw ZMotion `libzmotion.so` declarations (`ZMC_OpenEth` / `ZMC_Execute` /
//! `ZMC_Close`).
//!
//! # Source — the repo's own evidence, not a guess
//!
//! The signatures below are taken verbatim from this repo's ZMC scripts, which call
//! the vendor DLL through C# `DllImport` (`query-zmc.ps1`, `read-zmc-main.ps1`,
//! `extract-zmc-project.ps1`, all against `zmotion.dll` from RTSys 1.3.02):
//!
//! ```csharp
//! [DllImport(@"...\zmotion.dll", CallingConvention = StdCall, CharSet = Ansi)]
//! public static extern int ZMC_OpenEth(string ipaddr, out IntPtr handle);
//! [DllImport(@"...\zmotion.dll", CallingConvention = StdCall, CharSet = Ansi)]
//! public static extern int ZMC_Execute(IntPtr handle, string pszCommand,
//!     uint timeoutMs, StringBuilder pszResponse, uint uiResponseLen);
//! [DllImport(@"...\zmotion.dll", CallingConvention = StdCall)]
//! public static extern int ZMC_Close(IntPtr handle);
//! ```
//!
//! On Linux the same symbols are exported by `libzmotion.so` with the C ABI
//! (`extern "C"` here; the Windows `StdCall` does not apply). The motion commands
//! themselves are Zmotion BASIC, in the dialect of the fitted controller program
//! (`autorun.bas`, ZMC303X V4.34): `BASE(0,1)` + `MOVE(dx,dy)`, `RAPIDSTOP`,
//! `?MPOS(0), MPOS(1), MPOS(2)`.
//!
//! # SDK presence
//!
//! `libzmotion.so` is **not present on this host** (no ZMC SDK anywhere on the VM),
//! so this crate loads it at runtime with `dlopen` and compiles with no SDK
//! installed. Opening a driver without the library fails loudly with the exact paths
//! searched. On the machine host, install the ZMotion Linux SDK
//! (`libzmotion.so` — the Linux build of the same `zmotion` library the `.ps1`
//! scripts call on Windows) and point `ZMOTION_LIB_PATH` at it if it lives
//! outside the default search paths.
//!
//! # Windows — native `zmotion.dll` (no WSL)
//!
//! The machine host runs Windows 10 19044 LTSC, where WSL2 is impossible (the LTSC
//! image ships no `lxss.sys` / `LxssManager.dll`), so this crate also loads the
//! Windows DLL natively. Search order on Windows:
//!
//! 1. `$ZMOTION_LIB_PATH` — the full path to `zmotion.dll` (same meaning as on
//!    Linux: a file path, not a directory).
//! 2. Bare `zmotion.dll` — the normal Windows DLL search (put the RTSys folder on
//!    `PATH`, or copy the DLL next to the binary).
//!
//! No canonical install directory is baked in: the repo's own `.ps1` evidence
//! loads the DLL from the user's download folder
//! (`C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll`), not from an
//! installer location, and no verifiable standard path could be established —
//! so only the env var and the PATH search are used. If the host turns out to
//! have a standard RTSys install directory, add it here (and only here).
//!
//! Calling convention is `extern "system"`: on Windows that *is* `__stdcall`,
//! exactly as the repo's `.ps1` `DllImport`s declare
//! (`CallingConvention = StdCall`); on Linux it is plain C. The literal
//! `"stdcall"` spelling is not used: rustc rejects it on
//! `x86_64-pc-windows-msvc` (`unsupported_calling_conventions`, future
//! incompatible — rust-lang/rust#137018). ⚠ Still **unverified against the real
//! `zmotion.dll`** (it is not on this VM): the host gate is the first real
//! driver open against the controller at `192.168.0.11` — a wrong convention
//! would corrupt the call stack on the first `ZMC_OpenEth`, so run that open
//! with nothing else moving and watch the return code, never a blind move.
//!
//! # LLP64 audit (Windows x86_64) — no layout change needed
//!
//! Windows x86_64 is LLP64: C `long` / `unsigned long` are 32-bit, while on
//! Linux (LP64) they are 64-bit. This crate declares **no structs at all**, and
//! its three signatures use only pointers, `*const c_char`, and `u32`
//! (`ZMC_OpenEth(ipaddr, handle)`, `ZMC_Execute(handle, command, timeout_ms,
//! response, response_len)`, `ZMC_Close(handle)`) — nothing is C `long` /
//! `unsigned long`, so there is nothing for LLP64 to change. The signatures
//! are taken verbatim from the repo's `.ps1` `DllImport`s; the host smoke test
//! remains the gate for the DLL itself.

use std::ffi::c_void;
use std::path::PathBuf;

use libloading::{Library, Symbol};

/// Response buffer size for `ZMC_Execute`, bytes (matches the `.ps1` scripts' 4096).
pub const ZMC_RESPONSE_LEN: u32 = 4096;

/// Default controller address (`query-zmc.ps1`, `tools/zmc-modbus-probe.py`).
pub const ZMC_DEFAULT_IP: &str = "192.168.0.11";

/// The ZMotion C entry points this driver calls.
///
/// The function pointers use `extern "system"`: the platform's native ABI —
/// `__stdcall` on Windows and plain C on Linux. The repo's `.ps1` `DllImport`s
/// declare `CallingConvention = StdCall` for `zmotion.dll`; the Linux `.so`
/// exports plain C symbols.
///
/// The literal `"stdcall"` spelling is **not** used: rustc rejects it on
/// `x86_64-pc-windows-msvc` (`unsupported_calling_conventions`, future
/// incompatible — rust-lang/rust#137018; verified live: the `"stdcall"`
/// spelling warns on every entry point and "will become a hard error in a
/// future release"). On x86_64 the two ABIs lower to the same calling
/// convention anyway, so `"system"` is the faithful declaration. ⚠ Unverified
/// against the real `zmotion.dll`: see the module docs for the host gate.
pub struct ZmcApi {
    /// `ZMC_OpenEth(ipaddr, handle)` — returns `0` on success.
    pub open_eth: unsafe extern "system" fn(*const std::ffi::c_char, *mut *mut c_void) -> i32,
    /// `ZMC_Execute(handle, command, timeout_ms, response, response_len)`.
    pub execute: unsafe extern "system" fn(
        *mut c_void,
        *const std::ffi::c_char,
        u32,
        *mut std::ffi::c_char,
        u32,
    ) -> i32,
    /// `ZMC_Close(handle)`.
    pub close: unsafe extern "system" fn(*mut c_void) -> i32,
}

/// Linux search paths for `libzmotion.so`, in order.
///
/// `zmotion_lib_path` is `$ZMOTION_LIB_PATH` when set: a full file path to the
/// library. Kept separate from [`windows_search_paths`] so tests can assert
/// each platform's list without a host of that platform.
fn linux_search_paths(zmotion_lib_path: Option<String>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(p) = zmotion_lib_path {
        paths.push(PathBuf::from(p));
    }
    paths.push(PathBuf::from("/usr/local/lib/libzmotion.so"));
    paths.push(PathBuf::from("/usr/lib/libzmotion.so"));
    paths.push(PathBuf::from("/opt/ZMotion/lib/libzmotion.so"));
    paths.push(PathBuf::from("libzmotion.so"));
    paths
}

/// Windows search paths for `zmotion.dll`, in order.
///
/// `zmotion_lib_path` is `$ZMOTION_LIB_PATH` when set: a full file path to the
/// DLL. No canonical install directory is included — none could be verified
/// (see the module docs); the bare name relies on the RTSys folder being on
/// `PATH` or the DLL sitting next to the binary. This function is compiled on
/// Linux too, so tests can assert the Windows list here.
fn windows_search_paths(zmotion_lib_path: Option<String>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(p) = zmotion_lib_path {
        paths.push(PathBuf::from(p));
    }
    paths.push(PathBuf::from("zmotion.dll"));
    paths
}

/// Where the ZMotion library is looked for, in order.
///
/// Linux: `$ZMOTION_LIB_PATH`, then `/usr/local/lib/libzmotion.so`,
/// `/usr/lib/libzmotion.so`, `/opt/ZMotion/lib/libzmotion.so`, then bare
/// `libzmotion.so`. Windows: `$ZMOTION_LIB_PATH`, then bare `zmotion.dll`
/// (PATH search).
#[must_use]
pub fn sdk_search_paths() -> Vec<PathBuf> {
    let path = std::env::var("ZMOTION_LIB_PATH").ok();
    if cfg!(windows) {
        windows_search_paths(path)
    } else {
        linux_search_paths(path)
    }
}

/// Load the ZMotion library (`libzmotion.so` on Linux, `zmotion.dll` on
/// Windows) and resolve every entry point.
///
/// # Errors
/// [`libloading::Error`] if the library or any symbol is missing. The caller turns
/// this into [`crate::ZmcError::SdkNotFound`] with the searched paths.
pub fn load_library() -> Result<(Library, ZmcApi), libloading::Error> {
    let mut last_err = None;
    for path in sdk_search_paths() {
        match unsafe { Library::new(&path) } {
            Ok(lib) => {
                let api = unsafe { ZmcApi::load(&lib)? };
                return Ok((lib, api));
            }
            Err(e) => last_err = Some(e),
        }
    }
    // `sdk_search_paths` always returns at least one entry, so a last error exists.
    Err(last_err.expect("sdk_search_paths() returns at least one path"))
}

impl ZmcApi {
    /// Resolve every entry point from an already-loaded library.
    ///
    /// # Safety
    /// The library must be a genuine `libzmotion.so`: resolving a symbol of the
    /// wrong type from another library would be undefined behaviour. The caller
    /// guarantees the path (see `sdk_search_paths` in this module).
    pub unsafe fn load(lib: &Library) -> Result<Self, libloading::Error> {
        unsafe fn sym<T>(lib: &Library, name: &[u8]) -> Result<T, libloading::Error>
        where
            T: Copy,
        {
            let s: Symbol<'_, T> = unsafe { lib.get(name)? };
            Ok(*s)
        }
        Ok(Self {
            open_eth: unsafe { sym(lib, b"ZMC_OpenEth\0")? },
            execute: unsafe { sym(lib, b"ZMC_Execute\0")? },
            close: unsafe { sym(lib, b"ZMC_Close\0")? },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_paths() {
        // The Linux list is unchanged by the Windows port: env path first,
        // then the three system locations, then the bare name.
        assert_eq!(
            linux_search_paths(None),
            vec![
                PathBuf::from("/usr/local/lib/libzmotion.so"),
                PathBuf::from("/usr/lib/libzmotion.so"),
                PathBuf::from("/opt/ZMotion/lib/libzmotion.so"),
                PathBuf::from("libzmotion.so"),
            ]
        );
        assert_eq!(
            linux_search_paths(Some("/opt/zmc/zmotion.so".to_string())),
            vec![
                PathBuf::from("/opt/zmc/zmotion.so"),
                PathBuf::from("/usr/local/lib/libzmotion.so"),
                PathBuf::from("/usr/lib/libzmotion.so"),
                PathBuf::from("/opt/ZMotion/lib/libzmotion.so"),
                PathBuf::from("libzmotion.so"),
            ]
        );
        // The Windows list is asserted here on Linux (the function is compiled
        // on both platforms): env path first, then the bare DLL name for the
        // PATH search. Deliberately no canonical install directory — none
        // could be verified (see the module docs).
        assert_eq!(windows_search_paths(None), vec![PathBuf::from("zmotion.dll")]);
        assert_eq!(
            windows_search_paths(Some(
                r"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll".to_string()
            )),
            vec![
                PathBuf::from(r"C:\Users\easygo\Downloads\RTSys_1.3.02\RTSys\zmotion.dll"),
                PathBuf::from("zmotion.dll"),
            ]
        );
        // The public entry point dispatches on the build target: on this Linux
        // host it is the Linux list.
        assert_eq!(sdk_search_paths(), linux_search_paths(std::env::var("ZMOTION_LIB_PATH").ok()));
    }
}
