//! Raw Hikvision MVS C-SDK declarations (`MvCameraControl.h` / `libMvCameraControl.so`
//! on Linux, `MvCameraControl.dll` on Windows).
//!
//! # ⚠ Hand-written, NOT bindgen-verified — read before trusting
//!
//! The MVS SDK is **not installed on this host** (`/opt/MVS` does not exist), so these
//! declarations could not be generated with `bindgen` from the installed header. They
//! are hand-written from:
//!
//! * the public Hikvision MVS SDK documentation (`MvCameraControl.h`, v4.x),
//! * this repo's own evidence — `camera_service.py` (the Python `MvCameraControl_class`
//!   calls: `MV_CC_EnumDevices`, `MV_CC_CreateHandle`, `MV_CC_OpenDevice`,
//!   `MV_CC_StartGrabbing`, `MV_CC_GetOneFrameTimeout`, `MV_CC_StopGrabbing`,
//!   `MV_CC_CloseDevice`, `MV_CC_DestroyHandle`) and `docs/camera-integration.md`
//!   (the documented call sequence and the GenICam node names).
//!
//! **Before first use on the machine host, verify these against the installed header:**
//!
//! ```sh
//! # on the machine host, with the MVS SDK installed at /opt/MVS:
//! bindgen /opt/MVS/include/MvCameraControl.h --allowlist-type 'MV_.*' \
//!   --allowlist-function 'MV_CC_.*' -o /tmp/mvs_bindings.rs
//! # then diff the struct sizes/offsets against the `layout` test in this crate:
//! cargo test -p smt-vision-ffi layout -- --nocapture
//! ```
//!
//! **Host bindgen result (2026-12-01, real Windows `MvCameraControl.h`):** the gate
//! worked exactly as designed — it caught two wrong sizes before any camera-service
//! run, which would have been UB/segfault in `MV_CC_GetImageBuffer`:
//!
//! | Struct | `sys.rs` before | Real size (bindgen) |
//! |---|---|---|
//! | `MV_GIGE_DEVICE_INFO` | 216 (serial offset 164) | 216 (serial offset 164) — matches |
//! | `MV_USB3_DEVICE_INFO` | 540 (serial offset 396) | 540 (serial offset 396) — matches |
//! | `MV_CC_DEVICE_INFO` | 572 | **636** (union holds `MV_GENTL_VIR_DEVICE_INFO`, 604 bytes) |
//! | `MV_FRAME_OUT_INFO_EX` | 144 | **256** (`MV_FRAME_OUT` = 328) |
//!
//! The sizes in this file are now corrected to the bindgen totals. What the bindgen
//! **sizes alone do not settle** is the *field-level* layout of the tails: the
//! `mvs_real.rs` bindgen output file itself never reached this VM, so the tail
//! fields of `MV_FRAME_OUT_INFO_EX` (after `n_frame_len`) and the trailing bytes
//! of `MV_FRAME_OUT` (after `n_res`) are untyped reserved bytes, sized to the
//! bindgen totals. The driver never reads them. To type them, diff
//! `C:\temp\mvs_real.rs` field-by-field against this file (see the Windows gate
//! in the docs below) — until then, do not claim the tails match the header.
//!
//! The layouts are written defensively so a wrong guess fails **safely**:
//!
//! * Serial numbers are read from typed struct fields whose offsets are asserted in
//!   tests. If a layout is wrong, the serial does not match and the camera is reported
//!   "not found" — a loud refusal, never a wrong camera.
//! * Only the **leading** fields of `MV_FRAME_OUT_INFO_EX` are ever read (width,
//!   height, pixel type, frame number, frame length — the first 36 bytes, stable
//!   across SDK versions; the field order matches the official MVS SDK API
//!   reference). The tail is untyped reserved bytes sized so the struct totals
//!   256 (bindgen-confirmed), and `MV_FRAME_OUT` is exactly 328 bytes
//!   (bindgen-confirmed) — the SDK can never write past either struct.
//! * The library is loaded with `dlopen` at runtime (`libloading`), never linked at
//!   build time, so this crate compiles on any Linux without the SDK. Opening a camera
//!   without the SDK fails loudly with the exact paths that were tried.
//!
//! # Windows — native `MvCameraControl.dll` (no WSL)
//!
//! The machine host runs Windows 10 19044 LTSC, where WSL2 is impossible (the LTSC
//! image ships no `lxss.sys` / `LxssManager.dll`), so this crate also loads the
//! Windows DLL natively. Search order on Windows:
//!
//! 1. `$MVS_SDK_DIR\MvCameraControl.dll` — the env var names a directory **holding
//!    the DLL** (e.g. the runtime folder itself), unlike on Linux where it names
//!    the SDK root with `lib/64/` beneath it.
//! 2. `C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\MvCameraControl.dll`
//!    — the canonical MVS runtime location (confirmed from the MVS installer layout
//!    and the repo's own `camera_service.py`, which uses
//!    `C:\Program Files (x86)\MVS\Development\...`).
//! 3. Bare `MvCameraControl.dll` — the normal Windows DLL search (the MVS installer
//!    puts the runtime folder on `PATH`).
//!
//! Calling convention is `extern "system"`: `MvCameraControl.h` declares every
//! `MV_CC_*` entry point `__stdcall`, and the official Python sample loads the
//! DLL with `ctypes.WinDLL` (stdcall, not `ctypes.CDLL`/cdecl) — and `"system"`
//! *is* `__stdcall` on Windows and plain C on Linux. The literal `"stdcall"`
//! spelling is not used: rustc rejects it on `x86_64-pc-windows-msvc`
//! (`unsupported_calling_conventions`, future incompatible —
//! rust-lang/rust#137018). ⚠ Still **unverified against the real Windows
//! header/DLL** (neither is on this VM): the Windows host gate below applies
//! before the first camera-service run on the host.
//!
//! ```powershell
//! # on the Windows host, with MVS installed (PowerShell):
//! # 1. diff the Windows header against these declarations (needs bindgen +
//! #    the x86_64-pc-windows-msvc target; the header lives under Development):
//! bindgen "C:\Program Files (x86)\MVS\Development\Includes\MvCameraControl.h" `
//!   --allowlist-type "MV_CC_DEVICE_INFO.*|MV_FRAME_OUT.*|MV_GIGE_DEVICE_INFO|MV_USB3_DEVICE_INFO" `
//!   --target x86_64-pc-windows-msvc --output C:\temp\mvs_real.rs
//! # 2. compare the struct sizes/offsets in C:\temp\mvs_real.rs against the
//! #    `layout` test in this crate; a 4-byte drift is UB/segfault in
//! #    MV_CC_GetImageBuffer, not a clean error.
//! # 3. point the driver at the DLL if it is not on PATH:
//! $env:MVS_SDK_DIR = "C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64"
//! ```
//!
//! # LLP64 audit (Windows x86_64) — no layout change needed
//!
//! Windows x86_64 is LLP64: C `long` / `unsigned long` are 32-bit, while on
//! Linux (LP64) they are 64-bit. Every integer in these declarations is already
//! a fixed-width Rust type matching a fixed-width C type, so no layout changes
//! with the platform:
//!
//! * All struct fields are `u8` / `u16` / `u32` / `i32` / byte arrays — except
//!   `MvFrameOutInfoEx::n_host_time_stamp` (`i64`), whose header type is
//!   `int64_t`, **not** C `long`.
//! * All function parameters/returns are `u32` / `u16` / `i32` / `f32` /
//!   pointers. In particular `MV_CC_SetIntValue`'s value is C `unsigned int`
//!   (`u32`), and `MV_CC_GetOptimalPacketSize` returns C `int` (`i32`).
//! * No field or parameter anywhere in this module is C `long` / `unsigned long`.
//!
//! The `layout` test therefore asserts sizes/offsets that hold on LLP64 as well
//! as LP64; the host bindgen diff remains the gate for the header itself.

use std::ffi::{c_char, c_void};
use std::path::PathBuf;

use libloading::{Library, Symbol};

/// `MV_OK` — every MVS call returns `0` on success.
pub const MV_OK: i32 = 0;

/// `MV_E_NODATA` — no frame arrived within the timeout (maps to `CameraError::Timeout`
/// in `smt_vision::camera`).
///
/// From the public SDK error table (`MV_CC_GetImageBuffer` timeout path). The SDK
/// returns error codes as unsigned 32-bit values with the high bit set; as an `i32`
/// this is negative, which is how the C `int` return presents it.
pub const MV_E_NODATA: i32 = 0x8000_0006u32 as i32;

/// GigE Vision transport layer type (`MV_GIGE_DEVICE`).
pub const MV_GIGE_DEVICE: u32 = 0x0000_0001;
/// USB3 Vision transport layer type (`MV_USB_DEVICE`).
pub const MV_USB_DEVICE: u32 = 0x0000_0002;
/// Both transports, as passed to `MV_CC_EnumDevices`.
pub const MV_ALL_DEVICES: u32 = MV_GIGE_DEVICE | MV_USB_DEVICE;

/// Exclusive device access (`MV_ACCESS_Exclusive`).
pub const MV_ACCESS_EXCLUSIVE: u32 = 1;

/// GenICam pixel type `Mono8` (`PixelType_Gvsp_Mono8`, `0x01080001`).
pub const PIXEL_TYPE_MONO8: i32 = 0x0108_0001;

/// Maximum devices `MV_CC_EnumDevices` reports (`MV_MAX_DEVICE_NUM`).
pub const MV_MAX_DEVICE_NUM: usize = 256;

/// Default `MV_CC_GetImageBuffer` timeout, milliseconds.
pub const GRAB_TIMEOUT_MS: u32 = 1000;

/// `MV_GIGE_DEVICE_INFO` — GigE camera identity block.
///
/// Layout from the public header. `ch_serial_number` is at byte offset **164**
/// (asserted in tests); the camera's serial is a 16-byte NUL-terminated ASCII field.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MvGigeDeviceInfo {
    /// IP configuration option.
    pub n_ip_cfg_option: u32,
    /// Current IP configuration.
    pub n_ip_cfg_current: u32,
    /// Current IP address.
    pub n_current_ip: u32,
    /// Current subnet mask.
    pub n_current_sub_net_mask: u32,
    /// Default gateway (spelled `Defult` in the SDK header).
    pub n_defult_gate_way: u32,
    /// Manufacturer name.
    pub ch_manufacturer_name: [u8; 32],
    /// Model name (e.g. `MV-CB060-10GM-S-W`).
    pub ch_model_name: [u8; 32],
    /// Device version.
    pub ch_device_version: [u8; 32],
    /// Manufacturer-specific info.
    pub ch_manufacturer_specific_info: [u8; 48],
    /// Serial number, NUL-terminated ASCII (e.g. `DA6699970`).
    pub ch_serial_number: [u8; 16],
    /// User-defined name.
    pub ch_user_defined_name: [u8; 16],
    /// Network export flag.
    pub n_net_export: u32,
    /// Reserved.
    pub n_reserved: [u32; 4],
}

/// `MV_USB3_DEVICE_INFO` — USB3 camera identity block.
///
/// Layout from the public header. `ch_serial_number` is at byte offset **396**
/// (asserted in tests); the camera's serial is a 64-byte NUL-terminated ASCII field.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MvUsb3DeviceInfo {
    /// Control-in endpoint.
    pub crtl_in_end_point: u8,
    /// Control-out endpoint.
    pub crtl_out_end_point: u8,
    /// Stream endpoint.
    pub stream_end_point: u8,
    /// Event endpoint.
    pub event_end_point: u8,
    /// USB vendor ID.
    pub id_vendor: u16,
    /// USB product ID.
    pub id_product: u16,
    /// Device number.
    pub n_device_number: u32,
    /// Device GUID.
    pub ch_device_guid: [u8; 64],
    /// Vendor name.
    pub ch_vendor_name: [u8; 64],
    /// Model name (e.g. `MV-CU013-A0UM`).
    pub ch_model_name: [u8; 64],
    /// Family name.
    pub ch_family_name: [u8; 64],
    /// Device version.
    pub ch_device_version: [u8; 64],
    /// Manufacturer-specific info.
    pub ch_manufacturer_specific_info: [u8; 64],
    /// Serial number, NUL-terminated ASCII (e.g. `DA5607758`).
    pub ch_serial_number: [u8; 64],
    /// User-defined name.
    pub ch_user_defined_name: [u8; 64],
    /// USB BCD version.
    pub nbcd_usb: u32,
    /// USB device address.
    pub n_device_address: u32,
    /// Reserved.
    pub n_reserved: [u32; 2],
}

/// `MV_CC_DEVICE_INFO_SPECIFIC` — the transport-specific identity union.
///
/// Only the two transports fitted on this machine are typed. The union is 604
/// bytes: its largest member is `MV_GENTL_VIR_DEVICE_INFO` (604 bytes, per the
/// host bindgen result 2026-12-01), present here only as a correctly-sized
/// placeholder — the driver never reads GenTL fields and never enumerates a
/// GenTL device. GigE (216) and USB3 (540) stay at union offset 0, so serial
/// extraction is unaffected. The field-level layout of the GenTL member is
/// still unconfirmed (the `mvs_real.rs` bindgen output never reached this VM);
/// do not type it from memory.
#[repr(C)]
#[derive(Clone, Copy)]
pub union DeviceInfoSpecific {
    /// GigE identity block.
    pub gige: MvGigeDeviceInfo,
    /// USB3 identity block.
    pub usb3: MvUsb3DeviceInfo,
    /// Raw bytes, sized to the largest union member (`MV_GENTL_VIR_DEVICE_INFO`,
    /// 604 bytes per host bindgen).
    _pad: [u8; 604],
}

/// `MV_CC_DEVICE_INFO` — one enumerated device.
///
/// Total size 636 bytes (bindgen-confirmed): 32-byte header + 604-byte union.
/// `n_dev_type_info` is the MVS 4.x header field (`nDevTypeInfo`); older headers
/// had `nReserved[4]` in its place — the same 32 header bytes either way, and
/// the union still starts at offset 32. The SDK fills this in; this crate only
/// **reads** it (serial + transport type), so a layout error can only make a
/// camera unfindable, never misidentified.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MvCcDeviceInfo {
    /// Major version.
    pub n_major_ver: u16,
    /// Minor version.
    pub n_minor_ver: u16,
    /// MAC address (high).
    pub n_mac_addr_high: u32,
    /// MAC address (low).
    pub n_mac_addr_low: u32,
    /// Transport layer type (`MV_GIGE_DEVICE` / `MV_USB_DEVICE`).
    pub n_tlayer_type: u32,
    /// Device type info (MVS 4.x header; `nReserved[4]` on older headers).
    pub n_dev_type_info: u32,
    /// Reserved.
    pub n_reserved: [u32; 3],
    /// Transport-specific identity block.
    pub special_info: DeviceInfoSpecific,
}

/// `MV_CC_DEVICE_INFO_LIST` — the enumeration result.
///
/// `p_device_info` is a fixed array of 256 pointers (the SDK fills the first
/// `n_device_num` with pointers to its own device-info structs).
#[repr(C)]
pub struct MvCcDeviceInfoList {
    /// Number of devices found.
    pub n_device_num: u32,
    /// Per-device info pointers (valid for `0..n_device_num`).
    pub p_device_info: [*mut MvCcDeviceInfo; MV_MAX_DEVICE_NUM],
}

impl MvCcDeviceInfoList {
    /// Create a zeroed list for `MV_CC_EnumDevices` to fill.
    #[must_use]
    pub fn new() -> Self {
        Self { n_device_num: 0, p_device_info: [std::ptr::null_mut(); MV_MAX_DEVICE_NUM] }
    }
}

impl Default for MvCcDeviceInfoList {
    fn default() -> Self {
        Self::new()
    }
}

/// `MV_FRAME_OUT_INFO_EX` — frame metadata.
///
/// Only the leading fields are read by this crate (width, height, pixel type, frame
/// number, frame length — the first 36 bytes). Their order and types match the
/// official MVS SDK API reference, and the total size is 256 bytes
/// (bindgen-confirmed on the host 2026-12-01). Everything after `n_frame_len` is
/// untyped reserved bytes: the SDK has extended this struct across versions, and
/// this crate must not depend on the tail. The documented tail field order (MVS
/// SDK API reference, for the future field-by-field diff against `mvs_real.rs`)
/// is: `nSecondCount`, `nCycleCount`, `nCycleOffset`, `fGain`, `fExposureTime`,
/// `nAverageBrightness`, `nRed`, `nGreen`, `nBlue`, `nFrameCounter`,
/// `nTriggerIndex`, `nInput`, `nOutput`, `nOffsetX`, `nOffsetY`, `nChunkWidth`,
/// `nChunkHeight`, `nLostPacket`, `nUnparsedChunkNum`, `pUnparsedChunkContent`,
/// `nAligning`, `UnparsedChunkList`, `nExtendWidth`, `nExtendHeight`,
/// `nFrameLenEx`, `nExtraType`, `nSubImageNum`, `pstSubImage`, `SubImageList`,
/// `pUser`, `UserPtr`, `nFirstLineEncoderCount`, `nLastLineEncoderCount`,
/// `nReserved` — typed only when the bindgen output confirms their offsets.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MvFrameOutInfoEx {
    /// Frame width, pixels.
    pub n_width: u16,
    /// Frame height, pixels.
    pub n_height: u16,
    /// Pixel type (must be [`PIXEL_TYPE_MONO8`] for this driver).
    pub en_pixel_type: i32,
    /// SDK frame counter.
    pub n_frame_num: u32,
    /// Device timestamp (high).
    pub n_dev_time_stamp_high: u32,
    /// Device timestamp (low).
    pub n_dev_time_stamp_low: u32,
    /// Reserved.
    pub n_reserved0: u32,
    /// Host timestamp.
    pub n_host_time_stamp: i64,
    /// Frame payload length, bytes (`width * height` for `Mono8`).
    pub n_frame_len: u32,
    /// Trailing SDK fields — never read, reserved as bytes sized to the
    /// bindgen-confirmed total of 256 (36 bytes of typed fields + 220 here).
    _tail: [u8; 220],
}

/// `MV_FRAME_OUT` — one grabbed frame.
///
/// Total size is exactly 328 bytes (bindgen-confirmed on the host 2026-12-01):
/// `p_buf_addr` (8) + `st_frame_info` (256) + `n_res` (16) + 48 trailing
/// reserved bytes. The trailing 48 bytes are untyped — the real header's fields
/// after `nRes` are not typed here (the driver never reads them); confirm their
/// breakdown against `mvs_real.rs` before typing them. `p_buf_addr` points at
/// the SDK-owned buffer (valid until `MV_CC_FreeImageBuffer`).
#[repr(C)]
pub struct MvFrameOut {
    /// SDK-owned pixel buffer.
    pub p_buf_addr: *mut u8,
    /// Frame metadata.
    pub st_frame_info: MvFrameOutInfoEx,
    /// Reserved.
    pub n_res: [u32; 4],
    /// Trailing reserved bytes (48) completing the bindgen-confirmed 328.
    _slack: [u8; 48],
}

impl MvFrameOut {
    /// Create a zeroed frame-out for `MV_CC_GetImageBuffer` to fill.
    #[must_use]
    pub fn new() -> Self {
        Self {
            p_buf_addr: std::ptr::null_mut(),
            st_frame_info: MvFrameOutInfoEx {
                n_width: 0,
                n_height: 0,
                en_pixel_type: 0,
                n_frame_num: 0,
                n_dev_time_stamp_high: 0,
                n_dev_time_stamp_low: 0,
                n_reserved0: 0,
                n_host_time_stamp: 0,
                n_frame_len: 0,
                _tail: [0; 220],
            },
            n_res: [0; 4],
            _slack: [0; 48],
        }
    }
}

impl Default for MvFrameOut {
    fn default() -> Self {
        Self::new()
    }
}

/// The MVS C entry points this driver calls, loaded from the SDK library.
///
/// The function pointers use `extern "system"`: the platform's native ABI —
/// `__stdcall` on Windows and plain C on Linux. `MvCameraControl.h` declares
/// every `MV_CC_*` entry point `__stdcall`, and the official Python sample
/// loads the DLL with `ctypes.WinDLL` (stdcall, not `ctypes.CDLL`/cdecl);
/// the Linux `.so` exports plain C symbols.
///
/// The literal `"stdcall"` spelling is **not** used: rustc rejects it on
/// `x86_64-pc-windows-msvc` (`unsupported_calling_conventions`, future
/// incompatible — rust-lang/rust#137018; verified live: the `"stdcall"`
/// spelling warns on every entry point and "will become a hard error in a
/// future release"). On x86_64 the two ABIs lower to the same calling
/// convention anyway, so `"system"` is the faithful declaration. ⚠ Unverified
/// against the real Windows header/DLL: see the module docs for the host gate.
pub struct MvsApi {
    /// `MV_CC_EnumDevices(nTLayerType, pstDevList)`.
    pub enum_devices: unsafe extern "system" fn(u32, *mut MvCcDeviceInfoList) -> i32,
    /// `MV_CC_CreateHandle(handle, pstDevInfo)`.
    pub create_handle: unsafe extern "system" fn(*mut *mut c_void, *const MvCcDeviceInfo) -> i32,
    /// `MV_CC_OpenDevice(handle, nAccessMode, nSwitchoverKey)`.
    pub open_device: unsafe extern "system" fn(*mut c_void, u32, u16) -> i32,
    /// `MV_CC_CloseDevice(handle)`.
    pub close_device: unsafe extern "system" fn(*mut c_void) -> i32,
    /// `MV_CC_DestroyHandle(handle)`.
    pub destroy_handle: unsafe extern "system" fn(*mut c_void) -> i32,
    /// `MV_CC_StartGrabbing(handle)`.
    pub start_grabbing: unsafe extern "system" fn(*mut c_void) -> i32,
    /// `MV_CC_StopGrabbing(handle)`.
    pub stop_grabbing: unsafe extern "system" fn(*mut c_void) -> i32,
    /// `MV_CC_GetImageBuffer(handle, pstFrame, nMsec)`.
    pub get_image_buffer: unsafe extern "system" fn(*mut c_void, *mut MvFrameOut, u32) -> i32,
    /// `MV_CC_FreeImageBuffer(handle, pstFrame)`.
    pub free_image_buffer: unsafe extern "system" fn(*mut c_void, *mut MvFrameOut) -> i32,
    /// `MV_CC_ClearImageBuffer(handle)`.
    pub clear_image_buffer: unsafe extern "system" fn(*mut c_void) -> i32,
    /// `MV_CC_SetEnumValueByString(handle, strKey, sValue)`.
    pub set_enum_value_by_string:
        unsafe extern "system" fn(*mut c_void, *const c_char, *const c_char) -> i32,
    /// `MV_CC_SetFloatValue(handle, strKey, fValue)`.
    pub set_float_value: unsafe extern "system" fn(*mut c_void, *const c_char, f32) -> i32,
    /// `MV_CC_SetIntValue(handle, strKey, nValue)`.
    pub set_int_value: unsafe extern "system" fn(*mut c_void, *const c_char, u32) -> i32,
    /// `MV_CC_SetCommandValue(handle, strKey)`.
    pub set_command_value: unsafe extern "system" fn(*mut c_void, *const c_char) -> i32,
    /// `MV_CC_GetOptimalPacketSize(handle)` — returns the packet size, or `< 0` on error.
    pub get_optimal_packet_size: unsafe extern "system" fn(*mut c_void) -> i32,
}

/// Linux search paths for `libMvCameraControl.so`, in order.
///
/// `mvs_sdk_dir` is `$MVS_SDK_DIR` when set: on Linux it names the SDK root,
/// with `lib/64/` beneath it. Kept separate from
/// [`windows_search_paths`] so tests can assert each platform's list without
/// a host of that platform.
fn linux_search_paths(mvs_sdk_dir: Option<String>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(dir) = mvs_sdk_dir {
        paths.push(PathBuf::from(dir).join("lib/64/libMvCameraControl.so"));
    }
    paths.push(PathBuf::from("/opt/MVS/lib/64/libMvCameraControl.so"));
    paths.push(PathBuf::from("libMvCameraControl.so"));
    paths
}

/// Windows search paths for `MvCameraControl.dll`, in order.
///
/// `mvs_sdk_dir` is `$MVS_SDK_DIR` when set: on Windows it names a directory
/// **holding the DLL** (e.g. the runtime folder itself), not an SDK root.
/// The fixed entry is the canonical MVS runtime location
/// (`C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\`, 64-bit
/// installer layout); the bare name relies on the MVS installer putting that
/// folder on `PATH`. This function is compiled on Linux too, so tests can
/// assert the Windows list here.
fn windows_search_paths(mvs_sdk_dir: Option<String>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(dir) = mvs_sdk_dir {
        paths.push(PathBuf::from(dir).join("MvCameraControl.dll"));
    }
    paths.push(PathBuf::from(
        r"C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\MvCameraControl.dll",
    ));
    paths.push(PathBuf::from("MvCameraControl.dll"));
    paths
}

/// Where the MVS SDK is looked for, in order.
///
/// Linux: `$MVS_SDK_DIR/lib/64/libMvCameraControl.so`, then
/// `/opt/MVS/lib/64/libMvCameraControl.so`, then bare `libMvCameraControl.so`.
/// Windows: `$MVS_SDK_DIR\MvCameraControl.dll`, then the canonical runtime
/// `C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\MvCameraControl.dll`,
/// then bare `MvCameraControl.dll` (PATH search).
#[must_use]
pub fn sdk_search_paths() -> Vec<PathBuf> {
    let dir = std::env::var("MVS_SDK_DIR").ok();
    if cfg!(windows) {
        windows_search_paths(dir)
    } else {
        linux_search_paths(dir)
    }
}

/// Load the MVS library (`libMvCameraControl.so` on Linux,
/// `MvCameraControl.dll` on Windows) and resolve every entry point.
///
/// # Errors
/// [`libloading::Error`] if the library or any symbol is missing. The caller turns
/// this into [`crate::MvsError::SdkNotFound`] with the searched paths.
pub fn load_library() -> Result<(Library, MvsApi), libloading::Error> {
    let mut last_err = None;
    for path in sdk_search_paths() {
        match unsafe { Library::new(&path) } {
            Ok(lib) => {
                let api = unsafe { MvsApi::load(&lib)? };
                return Ok((lib, api));
            }
            Err(e) => last_err = Some(e),
        }
    }
    // `sdk_search_paths` always returns at least one entry, so a last error exists.
    Err(last_err.expect("sdk_search_paths() returns at least one path"))
}

impl MvsApi {
    /// Resolve every entry point from an already-loaded library.
    ///
    /// # Safety
    /// The library must be a genuine `libMvCameraControl.so`: resolving a symbol of
    /// the wrong type from another library would be undefined behaviour. The caller
    /// guarantees the path (see `sdk_search_paths` in this module).
    pub unsafe fn load(lib: &Library) -> Result<Self, libloading::Error> {
        // `Symbol<T>` borrows the library; copying the function pointer out keeps the
        // table owned alongside an `Arc<Library>` in the driver.
        unsafe fn sym<T>(lib: &Library, name: &[u8]) -> Result<T, libloading::Error>
        where
            T: Copy,
        {
            let s: Symbol<'_, T> = unsafe { lib.get(name)? };
            Ok(*s)
        }
        Ok(Self {
            enum_devices: unsafe { sym(lib, b"MV_CC_EnumDevices\0")? },
            create_handle: unsafe { sym(lib, b"MV_CC_CreateHandle\0")? },
            open_device: unsafe { sym(lib, b"MV_CC_OpenDevice\0")? },
            close_device: unsafe { sym(lib, b"MV_CC_CloseDevice\0")? },
            destroy_handle: unsafe { sym(lib, b"MV_CC_DestroyHandle\0")? },
            start_grabbing: unsafe { sym(lib, b"MV_CC_StartGrabbing\0")? },
            stop_grabbing: unsafe { sym(lib, b"MV_CC_StopGrabbing\0")? },
            get_image_buffer: unsafe { sym(lib, b"MV_CC_GetImageBuffer\0")? },
            free_image_buffer: unsafe { sym(lib, b"MV_CC_FreeImageBuffer\0")? },
            clear_image_buffer: unsafe { sym(lib, b"MV_CC_ClearImageBuffer\0")? },
            set_enum_value_by_string: unsafe { sym(lib, b"MV_CC_SetEnumValueByString\0")? },
            set_float_value: unsafe { sym(lib, b"MV_CC_SetFloatValue\0")? },
            set_int_value: unsafe { sym(lib, b"MV_CC_SetIntValue\0")? },
            set_command_value: unsafe { sym(lib, b"MV_CC_SetCommandValue\0")? },
            get_optimal_packet_size: unsafe { sym(lib, b"MV_CC_GetOptimalPacketSize\0")? },
        })
    }
}

/// Read the serial number out of an enumerated device's identity block.
///
/// The field depends on the transport: GigE carries a 16-byte serial, USB3 a 64-byte
/// one. Returns `None` for an unknown transport or a non-UTF-8/non-ASCII serial.
///
/// # Safety
/// `info` must point at a valid `MV_CC_DEVICE_INFO` filled by `MV_CC_EnumDevices`.
#[must_use]
pub unsafe fn device_serial(info: *const MvCcDeviceInfo) -> Option<String> {
    if info.is_null() {
        return None;
    }
    let info = unsafe { &*info };
    let raw: &[u8] = match info.n_tlayer_type {
        MV_GIGE_DEVICE => unsafe { &info.special_info.gige.ch_serial_number },
        MV_USB_DEVICE => unsafe { &info.special_info.usb3.ch_serial_number },
        _ => return None,
    };
    let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
    let text = raw.get(..end)?;
    if text.is_empty() || !text.is_ascii() {
        return None;
    }
    std::str::from_utf8(text).ok().map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Byte offset of a field, computed with `addr_of!` on a null base (sound: no
    /// dereference happens) and plain pointer casts — no `offset_of!`, so the
    /// workspace MSRV (1.75) holds.
    fn field_offset(field: *const u8) -> usize {
        field as usize
    }

    #[test]
    fn layout() {
        // These assert the layout *intent* of the hand-written declarations. On the
        // machine host, diff them against `bindgen` output from the installed
        // MvCameraControl.h before first use (see the module docs). The host
        // bindgen run 2026-12-01 corrected two sizes: MV_CC_DEVICE_INFO 572 -> 636
        // and MV_FRAME_OUT_INFO_EX 144 -> 256 (MV_FRAME_OUT 328).
        let gige_base = std::ptr::null::<MvGigeDeviceInfo>();
        let usb3_base = std::ptr::null::<MvUsb3DeviceInfo>();
        let info_base = std::ptr::null::<MvCcDeviceInfo>();
        let list_base = std::ptr::null::<MvCcDeviceInfoList>();
        let frame_info_base = std::ptr::null::<MvFrameOutInfoEx>();
        let frame_out_base = std::ptr::null::<MvFrameOut>();
        // `addr_of!` on a null base computes the field address without dereferencing;
        // the deref syntax still needs an `unsafe` block in this edition.
        assert_eq!(
            field_offset(unsafe { std::ptr::addr_of!((*gige_base).ch_serial_number) as *const u8 }),
            164
        );
        assert_eq!(
            field_offset(unsafe { std::ptr::addr_of!((*usb3_base).ch_serial_number) as *const u8 }),
            396
        );
        assert_eq!(size_of::<MvGigeDeviceInfo>(), 216);
        assert_eq!(size_of::<MvUsb3DeviceInfo>(), 540);
        assert_eq!(size_of::<DeviceInfoSpecific>(), 604);
        assert_eq!(size_of::<MvCcDeviceInfo>(), 636);
        assert_eq!(
            field_offset(unsafe { std::ptr::addr_of!((*info_base).special_info) as *const u8 }),
            32
        );
        assert_eq!(
            field_offset(unsafe { std::ptr::addr_of!((*list_base).p_device_info) as *const u8 }),
            8
        );
        assert_eq!(size_of::<MvFrameOutInfoEx>(), 256);
        assert_eq!(
            field_offset(unsafe {
                std::ptr::addr_of!((*frame_info_base).n_frame_len) as *const u8
            }),
            32
        );
        assert_eq!(size_of::<MvFrameOut>(), 328);
        assert_eq!(
            field_offset(unsafe {
                std::ptr::addr_of!((*frame_out_base).st_frame_info) as *const u8
            }),
            8
        );
        // Print the numbers so a bindgen diff is one command away.
        println!("MvGigeDeviceInfo serial offset: 164, size: 216");
        println!("MvUsb3DeviceInfo serial offset: 396, size: 540");
        println!("MvCcDeviceInfo size: 636 (union 604)");
        println!("MvFrameOutInfoEx size: 256");
        println!("MvFrameOut size: 328");
    }

    #[test]
    fn search_paths() {
        // The Linux list is unchanged by the Windows port: env dir first, then
        // the canonical /opt/MVS path, then the bare name.
        assert_eq!(
            linux_search_paths(None),
            vec![
                PathBuf::from("/opt/MVS/lib/64/libMvCameraControl.so"),
                PathBuf::from("libMvCameraControl.so"),
            ]
        );
        // Env-derived entries are built with `join`, so the expectation uses
        // the host separator (a literal backslash string would only match on
        // Windows).
        assert_eq!(
            linux_search_paths(Some("/sdk".to_string())),
            vec![
                PathBuf::from("/sdk").join("lib/64/libMvCameraControl.so"),
                PathBuf::from("/opt/MVS/lib/64/libMvCameraControl.so"),
                PathBuf::from("libMvCameraControl.so"),
            ]
        );
        // The Windows list is asserted here on Linux (the function is compiled
        // on both platforms): env dir first, then the canonical 64-bit runtime
        // location, then the bare DLL name for the PATH search.
        assert_eq!(
            windows_search_paths(None),
            vec![
                PathBuf::from(
                    r"C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\MvCameraControl.dll"
                ),
                PathBuf::from("MvCameraControl.dll"),
            ]
        );
        assert_eq!(
            windows_search_paths(Some(r"C:\MVS\Runtime\Win64_x64".to_string())),
            vec![
                PathBuf::from(r"C:\MVS\Runtime\Win64_x64").join("MvCameraControl.dll"),
                PathBuf::from(
                    r"C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\MvCameraControl.dll"
                ),
                PathBuf::from("MvCameraControl.dll"),
            ]
        );
        // The public entry point dispatches on the build target: on this Linux
        // host it is the Linux list, on Windows the Windows list. (A previous
        // version asserted the Linux list unconditionally, so it failed on the
        // Windows host — the Linux list itself was never wrong.)
        if cfg!(windows) {
            assert_eq!(sdk_search_paths(), windows_search_paths(std::env::var("MVS_SDK_DIR").ok()));
        } else {
            assert_eq!(sdk_search_paths(), linux_search_paths(std::env::var("MVS_SDK_DIR").ok()));
        }
    }

    #[test]
    fn serial_extraction() {
        let mut gige = MvGigeDeviceInfo {
            n_ip_cfg_option: 0,
            n_ip_cfg_current: 0,
            n_current_ip: 0,
            n_current_sub_net_mask: 0,
            n_defult_gate_way: 0,
            ch_manufacturer_name: [0; 32],
            ch_model_name: [0; 32],
            ch_device_version: [0; 32],
            ch_manufacturer_specific_info: [0; 48],
            ch_serial_number: [0; 16],
            ch_user_defined_name: [0; 16],
            n_net_export: 0,
            n_reserved: [0; 4],
        };
        gige.ch_serial_number[..9].copy_from_slice(b"DA6699970");
        let info = MvCcDeviceInfo {
            n_major_ver: 4,
            n_minor_ver: 0,
            n_mac_addr_high: 0,
            n_mac_addr_low: 0,
            n_tlayer_type: MV_GIGE_DEVICE,
            n_dev_type_info: 0,
            n_reserved: [0; 3],
            special_info: DeviceInfoSpecific { gige },
        };
        assert_eq!(unsafe { device_serial(&info) }.as_deref(), Some("DA6699970"));

        let mut usb3 = MvUsb3DeviceInfo {
            crtl_in_end_point: 0,
            crtl_out_end_point: 0,
            stream_end_point: 0,
            event_end_point: 0,
            id_vendor: 0,
            id_product: 0,
            n_device_number: 0,
            ch_device_guid: [0; 64],
            ch_vendor_name: [0; 64],
            ch_model_name: [0; 64],
            ch_family_name: [0; 64],
            ch_device_version: [0; 64],
            ch_manufacturer_specific_info: [0; 64],
            ch_serial_number: [0; 64],
            ch_user_defined_name: [0; 64],
            nbcd_usb: 0,
            n_device_address: 0,
            n_reserved: [0; 2],
        };
        usb3.ch_serial_number[..9].copy_from_slice(b"DA5607758");
        let info = MvCcDeviceInfo {
            n_major_ver: 4,
            n_minor_ver: 0,
            n_mac_addr_high: 0,
            n_mac_addr_low: 0,
            n_tlayer_type: MV_USB_DEVICE,
            n_dev_type_info: 0,
            n_reserved: [0; 3],
            special_info: DeviceInfoSpecific { usb3 },
        };
        assert_eq!(unsafe { device_serial(&info) }.as_deref(), Some("DA5607758"));

        // Unknown transport: no serial, never a wrong match.
        let info = MvCcDeviceInfo {
            n_major_ver: 4,
            n_minor_ver: 0,
            n_mac_addr_high: 0,
            n_mac_addr_low: 0,
            n_tlayer_type: 0x0000_0004,
            n_dev_type_info: 0,
            n_reserved: [0; 3],
            special_info: DeviceInfoSpecific { _pad: [0; 604] },
        };
        assert_eq!(unsafe { device_serial(&info) }, None);
        assert_eq!(unsafe { device_serial(std::ptr::null()) }, None);
    }
}
