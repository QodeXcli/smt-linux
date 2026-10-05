//! The fifteen `extern` declarations, and nothing else.
//!
//! ## ✓ Where these signatures come from — `MvCameraControl.h`, 2026-10-05
//!
//! `docs/MOTION-CONTROLLER-SELECTION.md` §14 sets the rule: **"Do not reconstruct
//! signatures from `nm`. The headers, or nothing."** `docs/hikvision-sdk-findings.md`
//! recorded why that rule blocked this binding — the owner's
//! `libMvCameraControl.so.4.8.2.1` exports all 308 entry points and is **stripped**, so
//! the symbol table yields names and no types, exactly as the first `zmotion.dll` did.
//!
//! The owner then supplied the headers themselves: `MvCameraControl.h` (3554 lines),
//! `CameraParams.h`, `PixelType.h`, `MvErrorDefine.h`, `MvISPErrorDefine.h`,
//! `ObsoleteCamParams.h` and `MvObsoleteInterfaces.h`. Every declaration below is
//! transcribed from `MvCameraControl.h` with its line number, and every name was checked
//! to exist in that `.so`'s dynamic symbol table.
//!
//! The header wraps everything in `extern "C"` (line 62), which is why all 308 exports
//! are undecorated and why none could carry a type.
//!
//! ⚠ The header writes `__stdcall` on every function. On **x86-64 Windows there is one
//! calling convention**, so `extern "C"` here is that same ABI — the same reasoning as
//! `smt_zmc_ffi::raw`, and the same reason this crate refuses to build for a 32-bit host.
//!
//! ⚠ `MV_CC_OpenDevice` appears twice in the header, at lines 506 and 508: the second is
//! the C++ overload with default arguments. There is one exported symbol, taking three
//! parameters, and that is what is declared here — the defaults are a compile-time
//! convenience in C++ and do not exist on the wire.
//!
//! ## ⚠⚠ An export table is part of the contract, and it is version-dependent
//!
//! The owner supplied the machine's own `MvCameraControl.dll` on 2026-10-05. It is
//! `PE32+ x86-64` — the right architecture — and an **older build**: 135 `MV_CC_*` exports
//! where the 4.8.2.1 library has 308, linked against GenICam `VC120`. All but one of the
//! functions below are in it; `MV_CC_SaveImageEx3` is **not**, so this file binds
//! `MV_CC_SaveImageEx2`, which both that DLL and the current library export.
//!
//! That matters more than it looks, because `raw-dylib` resolves imports **when the process
//! loads**. A declaration the runtime does not satisfy is not a failure on first call; it
//! stops the executable starting. So every name here was checked against the DLL that is
//! actually on the machine, not only against the header that declares it.
//!
//! ## Why only fifteen
//!
//! The SDK offers 308 entry points in its current build. A live view and a triggered grab
//! need: enumerate, create, open, configure, tune the GigE link, start, grab, encode, free,
//! stop, close, destroy. Each extra declaration is another width to get right for no gain,
//! and the ones not declared here cannot be reached from this workspace at all.
//!
//! See `docs/hikvision-sdk-findings.md`.

use core::ffi::{c_char, c_int};

use crate::types::{MvCcDeviceInfo, MvCcDeviceInfoList, MvFrameOut, MvHandle, MvSaveImageParamEx};

// `kind = "raw-dylib"` builds the import table straight from these declarations, so no
// vendor `.lib` has to be present at link time — only `MvCameraControl.dll` (and the
// libraries it loads) findable at run time. ✓ That is why this crate can be written and
// tested without the Windows x64 import library the owner was asked for: the DLL the MVS
// installer already puts on the machine is enough.
#[link(name = "MvCameraControl", kind = "raw-dylib")]
extern "C" {
    /// The SDK's own version, as `MMmmbbbb` packed into four bytes. Not needed to grab a
    /// frame; declared because it is the one call that proves the DLL loaded and answered
    /// before anything is opened.
    ///
    /// `MvCameraControl.h` line 261:
    /// `MV_CAMCTRL_API unsigned int __stdcall MV_CC_GetSDKVersion();`
    pub fn MV_CC_GetSDKVersion() -> u32;

    /// Enumerate devices of the given transport layers (a bit mask, e.g.
    /// `MV_GIGE_DEVICE | MV_USB_DEVICE`) into `pst_dev_list`. Returns `MV_OK` (`0`).
    ///
    /// ⚠ The list's pointers are SDK-owned and are invalidated by the next enumeration.
    ///
    /// `MvCameraControl.h` line 308:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_EnumDevices(IN unsigned int nTLayerType,
    /// IN OUT MV_CC_DEVICE_INFO_LIST* pstDevList);`
    pub fn MV_CC_EnumDevices(n_tlayer_type: u32, pst_dev_list: *mut MvCcDeviceInfoList) -> c_int;

    /// Create a handle for one enumerated device. Writes it through `handle`.
    ///
    /// `MvCameraControl.h` line 468:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_CreateHandle(IN OUT void ** handle,
    /// IN const MV_CC_DEVICE_INFO* pstDevInfo);`
    pub fn MV_CC_CreateHandle(handle: *mut MvHandle, pst_dev_info: *const MvCcDeviceInfo) -> c_int;

    /// Open the device. `n_access_mode` is one of the `MV_ACCESS_*` constants;
    /// `n_switchover_key` is `0` unless seizing control from another application.
    ///
    /// `MvCameraControl.h` line 506:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_OpenDevice(IN void* handle,
    /// IN unsigned int nAccessMode, IN unsigned short nSwitchoverKey);`
    pub fn MV_CC_OpenDevice(handle: MvHandle, n_access_mode: u32, n_switchover_key: u16) -> c_int;

    /// Close a device opened by [`MV_CC_OpenDevice`].
    ///
    /// `MvCameraControl.h` line 581:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_CloseDevice(IN void* handle);`
    pub fn MV_CC_CloseDevice(handle: MvHandle) -> c_int;

    /// Destroy a handle created by [`MV_CC_CreateHandle`].
    ///
    /// `MvCameraControl.h` line 596:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_DestroyHandle(IN void * handle);`
    pub fn MV_CC_DestroyHandle(handle: MvHandle) -> c_int;

    /// Begin streaming.
    ///
    /// `MvCameraControl.h` line 673:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_StartGrabbing(IN void* handle);`
    pub fn MV_CC_StartGrabbing(handle: MvHandle) -> c_int;

    /// Stop streaming.
    ///
    /// `MvCameraControl.h` line 688:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_StopGrabbing(IN void* handle);`
    pub fn MV_CC_StopGrabbing(handle: MvHandle) -> c_int;

    /// Take the next frame, waiting up to `n_msec` milliseconds. On `MV_OK` the frame's
    /// `p_buf_addr` is borrowed from the SDK and **must** be returned with
    /// [`MV_CC_FreeImageBuffer`].
    ///
    /// ⚠ The header is explicit that without freeing, the number of outstanding frames is
    /// capped by `MV_CC_SetImageNodeNum` — default **one**. So a grab that forgets to free
    /// does not leak quietly, it stops the stream after the first frame.
    ///
    /// `MvCameraControl.h` line 714:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_GetImageBuffer(IN void* handle,
    /// IN OUT MV_FRAME_OUT* pstFrame, IN unsigned int nMsec);`
    pub fn MV_CC_GetImageBuffer(handle: MvHandle, pst_frame: *mut MvFrameOut, n_msec: u32)
        -> c_int;

    /// Return a frame taken by [`MV_CC_GetImageBuffer`].
    ///
    /// `MvCameraControl.h` line 733:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_FreeImageBuffer(IN void* handle,
    /// IN MV_FRAME_OUT* pstFrame);`
    pub fn MV_CC_FreeImageBuffer(handle: MvHandle, pst_frame: *mut MvFrameOut) -> c_int;

    /// Encode a raw frame into a caller-owned buffer — BMP or JPEG.
    ///
    /// This is the whole reason no image-encoder dependency is added to this workspace:
    /// the SDK carries one, and it already knows every Bayer and packed-colour format its
    /// own cameras produce.
    ///
    /// ## ⚠ Why `Ex2` and not `Ex3`, which the newer header prefers
    ///
    /// The owner supplied this machine's actual `MvCameraControl.dll` on 2026-10-05 and it
    /// is an **older MVS build** — 135 `MV_CC_*` exports against the 4.8.2.1 library's 308,
    /// linked to GenICam `VC120` — which does **not export `MV_CC_SaveImageEx3`**. With
    /// `kind = "raw-dylib"` an import is resolved when the process loads, so declaring a
    /// function the DLL lacks does not fail on first use: it stops `smt.exe` starting at
    /// all, on the one computer it is for.
    ///
    /// `MV_CC_SaveImageEx2` is exported by that DLL **and** by the current library, so it
    /// is the one declaration that works on both. The newer header marks it obsolete in
    /// favour of `Ex3`, whose only functional gain is `unsigned int` dimensions instead of
    /// `unsigned short`; [`crate::types::MvSaveImageParamEx`] records the resulting cap and
    /// `camera::MvsCamera::grab_jpeg` refuses a frame that exceeds it.
    ///
    /// `MvObsoleteInterfaces.h` line 1872:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_SaveImageEx2(IN void* handle,
    /// MV_SAVE_IMAGE_PARAM_EX* pstSaveParam);`
    pub fn MV_CC_SaveImageEx2(handle: MvHandle, pst_save_param: *mut MvSaveImageParamEx) -> c_int;

    /// Set a GenICam enumeration node by its symbolic name, e.g.
    /// `("TriggerMode", "Off")`.
    ///
    /// By name rather than by number on purpose: `MV_CC_SetEnumValue` takes the numeric
    /// entry, which differs between camera models, and a wrong number would silently
    /// select a different mode.
    ///
    /// `MvCameraControl.h` line 1382:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_SetEnumValueByString(IN void* handle,
    /// IN const char* strKey, IN const char* strValue);`
    pub fn MV_CC_SetEnumValueByString(
        handle: MvHandle,
        str_key: *const c_char,
        str_value: *const c_char,
    ) -> c_int;

    /// Execute a GenICam command node, e.g. `"TriggerSoftware"`.
    ///
    /// `MvCameraControl.h` line 1513:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_SetCommandValue(IN void* handle,
    /// IN const char* strKey);`
    pub fn MV_CC_SetCommandValue(handle: MvHandle, str_key: *const c_char) -> c_int;

    /// Ask the SDK for the best stream packet size for this camera's link, and return it.
    ///
    /// ⚠ Unlike every other call here, a **positive return is the answer, not a status**:
    /// the header's `@return` is *"最佳packetsize" / "Returns optimal packet size"*. An
    /// error comes back with the top bit set, which is negative as a `c_int`. So the caller
    /// tests `> 0`, and `crate::error::describe_code` is only meaningful for the rest.
    ///
    /// ⚠ Must be called **after `MV_CC_OpenDevice` and before `MV_CC_StartGrabbing`**, and
    /// the header states it is **not supported on USB3 Vision or CameraLink** devices —
    /// which is why `crate::device::Transport::tunes_stream_packet_size` exists rather than
    /// a string comparison.
    ///
    /// `MvCameraControl.h` line 2189:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_GetOptimalPacketSize(IN void* handle);`
    pub fn MV_CC_GetOptimalPacketSize(handle: MvHandle) -> c_int;

    /// Set a 64-bit GenICam integer node, e.g. `("GevSCPSPacketSize", 8164)`.
    ///
    /// `MvCameraControl.h` line 1285:
    /// `MV_CAMCTRL_API int __stdcall MV_CC_SetIntValueEx(IN void* handle,
    /// IN const char* strKey, IN int64_t nValue);`
    pub fn MV_CC_SetIntValueEx(handle: MvHandle, str_key: *const c_char, n_value: i64) -> c_int;
}
