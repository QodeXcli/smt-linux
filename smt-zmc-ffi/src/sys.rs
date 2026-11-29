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

use std::ffi::c_void;
use std::path::PathBuf;

use libloading::{Library, Symbol};

/// Response buffer size for `ZMC_Execute`, bytes (matches the `.ps1` scripts' 4096).
pub const ZMC_RESPONSE_LEN: u32 = 4096;

/// Default controller address (`query-zmc.ps1`, `tools/zmc-modbus-probe.py`).
pub const ZMC_DEFAULT_IP: &str = "192.168.0.11";

/// The ZMotion C entry points this driver calls.
pub struct ZmcApi {
    /// `ZMC_OpenEth(ipaddr, handle)` — returns `0` on success.
    pub open_eth: unsafe extern "C" fn(*const std::ffi::c_char, *mut *mut c_void) -> i32,
    /// `ZMC_Execute(handle, command, timeout_ms, response, response_len)`.
    pub execute: unsafe extern "C" fn(
        *mut c_void,
        *const std::ffi::c_char,
        u32,
        *mut std::ffi::c_char,
        u32,
    ) -> i32,
    /// `ZMC_Close(handle)`.
    pub close: unsafe extern "C" fn(*mut c_void) -> i32,
}

/// Where `libzmotion.so` is looked for, in order.
#[must_use]
pub fn sdk_search_paths() -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Ok(p) = std::env::var("ZMOTION_LIB_PATH") {
        paths.push(PathBuf::from(p));
    }
    paths.push(PathBuf::from("/usr/local/lib/libzmotion.so"));
    paths.push(PathBuf::from("/usr/lib/libzmotion.so"));
    paths.push(PathBuf::from("/opt/ZMotion/lib/libzmotion.so"));
    paths.push(PathBuf::from("libzmotion.so"));
    paths
}

/// Load `libzmotion.so` and resolve every entry point.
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
