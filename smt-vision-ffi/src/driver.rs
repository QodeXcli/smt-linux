//! Hikvision MVS camera driver implementing [`PixelCamera`] (and the legacy
//! [`Camera`] trait) over the C SDK loaded at runtime.
//!
//! # How it works
//!
//! 1. `dlopen` the MVS library (`libMvCameraControl.so` on Linux,
//!    `MvCameraControl.dll` on Windows — see `sys::sdk_search_paths`) — the crate
//!    compiles with no SDK present; opening a camera without it fails loudly.
//! 2. `MV_CC_EnumDevices(GIGE | USB)` and match the camera **by serial number only**
//!    (`TOP_MARK_SERIAL` / `BOTTOM_COMPONENT_SERIAL`, `docs/camera-integration.md`).
//!    Enumeration order is not stable across reboots — it is never used.
//! 3. `CreateHandle` → `OpenDevice(Exclusive)` → configure the GenICam node map
//!    (`PixelFormat=Mono8`, `ExposureAuto=Off`, `GainAuto=Off`,
//!    `AcquisitionMode=Continuous`, `TriggerMode=On`, `TriggerSource=Software`) →
//!    `StartGrabbing`.
//! 4. Per frame: `ClearImageBuffer` (when stale frames must be discarded) →
//!    `TriggerSoftware` → `GetImageBuffer` → copy the `Mono8` payload →
//!    `FreeImageBuffer`.
//!
//! # ⚠ Safety residuals
//!
//! This driver moves no hardware and makes no safety decision (Axiom A2) — it only
//! acquires pixels. The E-stop notes in `smt-contract` still apply to everything
//! downstream that turns pixels into motion.

use std::ffi::{c_void, CString};
use std::sync::Arc;
use std::time::Instant;

use libloading::Library;
use smt_contract::time::{DurationNs, TimePoint};
use smt_vision::camera::{Camera, CameraError, CameraId, FrameHandle};
use smt_vision::frame::{GrayFrame, PixelCamera, BOTTOM_COMPONENT_SERIAL, TOP_MARK_SERIAL};

use crate::sys::{
    device_serial, load_library, MvCcDeviceInfoList, MvFrameOut, MvsApi, GRAB_TIMEOUT_MS,
    MV_ACCESS_EXCLUSIVE, MV_ALL_DEVICES, MV_E_NODATA, MV_OK, PIXEL_TYPE_MONO8,
};

/// Why an MVS camera could not be opened or driven.
#[derive(Debug)]
pub enum MvsError {
    /// The MVS SDK library was not found at any searched path, or a symbol was
    /// missing. Install the MVS SDK on the machine host (Linux: `/opt/MVS`;
    /// Windows: the MVS installer runtime,
    /// `C:\Program Files (x86)\Common Files\MVS\Runtime\Win64_x64\`).
    SdkNotFound(String),
    /// No enumerated device carries this serial number.
    CameraNotFound(String),
    /// An SDK call failed: (call name, return code).
    SdkCall(&'static str, i32),
    /// The SDK returned a frame this driver cannot use (wrong pixel format or size).
    BadFrame(String),
    /// A parameter was invalid before any SDK call was made.
    InvalidParameter(&'static str),
}

impl std::fmt::Display for MvsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::SdkNotFound(e) => write!(f, "MVS SDK not found: {e}"),
            Self::CameraNotFound(s) => write!(f, "no MVS camera with serial {s} enumerated"),
            Self::SdkCall(call, code) => write!(f, "{call} failed with MVS code {code:#010x}"),
            Self::BadFrame(e) => write!(f, "unusable frame from SDK: {e}"),
            Self::InvalidParameter(e) => write!(f, "invalid parameter: {e}"),
        }
    }
}

impl std::error::Error for MvsError {}

impl From<MvsError> for CameraError {
    fn from(e: MvsError) -> Self {
        CameraError::Sdk(e.to_string())
    }
}

/// A loaded MVS library (`libMvCameraControl.so` / `MvCameraControl.dll`) with
/// every entry point resolved.
///
/// The `Library` is kept alive in the `Arc` so the function pointers in `api` can
/// never dangle.
struct MvsLibrary {
    /// Owns the `dlopen` handle (kept alive for the function pointers).
    _lib: Library,
    /// Resolved entry points.
    api: MvsApi,
}

impl MvsLibrary {
    /// Load the SDK and resolve the API.
    ///
    /// # Errors
    /// [`MvsError::SdkNotFound`] when the library or any symbol is missing.
    fn load() -> Result<Arc<Self>, MvsError> {
        let (lib, api) = load_library().map_err(|e| {
            MvsError::SdkNotFound(format!(
                "{e}; searched: {}",
                crate::sys::sdk_search_paths()
                    .iter()
                    .map(|p| p.display().to_string())
                    .collect::<Vec<_>>()
                    .join(", ")
            ))
        })?;
        Ok(Arc::new(Self { _lib: lib, api }))
    }
}

/// One physical Hikvision camera, opened by serial number.
///
/// `PixelCamera` is the seam the pure-Rust vision pipeline drives
/// (`auto_exposure`, `autofocus`, `async_runtime`); the legacy [`Camera`] trait is
/// implemented as well so the existing `pipeline::align` path can use the same
/// driver. `Drop` stops grabbing and closes the device (best-effort, never panics).
pub struct MvsCamera {
    /// Which physical camera this is.
    id: CameraId,
    /// Confirmed serial number (the only identity this driver trusts).
    serial: String,
    /// Loaded SDK (kept alive for the whole camera lifetime).
    lib: Arc<MvsLibrary>,
    /// Opaque SDK handle (`void*`).
    ///
    /// Only ever touched through `&mut self` driver methods, so no sharing — the
    /// raw pointer is `Send` and the struct is `Send` as required by [`PixelCamera`].
    handle: *mut c_void,
    /// Last successfully applied exposure, microseconds.
    exposure_us: f64,
    /// Last successfully applied gain, dB.
    gain_db: f64,
}

// SAFETY: the SDK handle is an opaque pointer that is only ever touched through
// `&mut self` driver methods; the camera is never shared between threads (the
// `PixelCamera` trait takes `&mut self`), and `Drop` runs once on the owning
// thread after all `&mut` uses end. The library is reference-counted in the
// `Arc`, so the handle can never outlive it. (`*mut c_void` is not `Send` on its
// own because `c_void` is an extern type.)
unsafe impl Send for MvsCamera {}

impl MvsCamera {
    /// The serial number this camera was opened by (the only identity trusted).
    #[must_use]
    pub fn serial(&self) -> &str {
        &self.serial
    }

    /// Open the top-mark camera (`MV-CB060-10GM-S-W`, serial `DA6699970`).
    ///
    /// # Errors
    /// [`MvsError`] when the SDK is missing, the camera is not enumerated, or any
    /// SDK call fails.
    pub fn open_top() -> Result<Self, MvsError> {
        Self::open_by_serial(CameraId::TopMark, TOP_MARK_SERIAL)
    }

    /// Open the bottom fly-vision camera (`MV-CU013-A0UM`, serial `DA5607758`).
    ///
    /// # Errors
    /// [`MvsError`] when the SDK is missing, the camera is not enumerated, or any
    /// SDK call fails.
    pub fn open_bottom() -> Result<Self, MvsError> {
        Self::open_by_serial(CameraId::BottomComponent, BOTTOM_COMPONENT_SERIAL)
    }

    /// Open the camera carrying `serial` and bind it to `id`.
    ///
    /// The serial is the only identity used — never the enumeration index
    /// (`docs/camera-integration.md`: order is not stable across reboots).
    ///
    /// # Errors
    /// [`MvsError`] when the SDK is missing, no enumerated device carries `serial`,
    /// or any SDK call fails.
    pub fn open_by_serial(id: CameraId, serial: &str) -> Result<Self, MvsError> {
        let lib = MvsLibrary::load()?;
        let api = &lib.api;

        let mut list = MvCcDeviceInfoList::new();
        let ret = unsafe { (api.enum_devices)(MV_ALL_DEVICES, &mut list) };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_EnumDevices", ret));
        }

        let mut found: Option<*const crate::sys::MvCcDeviceInfo> = None;
        for entry in list.p_device_info.iter().take(list.n_device_num as usize) {
            if entry.is_null() {
                continue;
            }
            if unsafe { device_serial(*entry) }.as_deref() == Some(serial) {
                found = Some(*entry);
                break;
            }
        }
        let Some(info) = found else {
            return Err(MvsError::CameraNotFound(serial.to_owned()));
        };

        let mut handle: *mut c_void = std::ptr::null_mut();
        let ret = unsafe { (api.create_handle)(&mut handle, info) };
        if ret != MV_OK || handle.is_null() {
            return Err(MvsError::SdkCall("MV_CC_CreateHandle", ret));
        }

        let mut cam = Self {
            id,
            serial: serial.to_owned(),
            lib: Arc::clone(&lib),
            handle,
            exposure_us: 0.0,
            gain_db: 0.0,
        };
        if let Err(e) = cam.configure_and_start() {
            // Tear the half-opened device down; never leak a handle.
            unsafe {
                (lib.api.close_device)(handle);
                (lib.api.destroy_handle)(handle);
            }
            return Err(e);
        }
        Ok(cam)
    }

    /// Open the device exclusively, configure the node map, and start grabbing.
    ///
    /// Called once from [`Self::open_by_serial`]; on failure the caller closes the
    /// handle. GenICam settings follow `docs/camera-integration.md` (the full
    /// HikRobot/GenICam standard, not a minimal shim): fixed `Mono8`, manual exposure
    /// and gain, continuous acquisition, software trigger (hardware `Line0` trigger
    /// is Phase 4 firmware work).
    fn configure_and_start(&mut self) -> Result<(), MvsError> {
        let api = &self.lib.api;
        let ret = unsafe { (api.open_device)(self.handle, MV_ACCESS_EXCLUSIVE, 0) };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_OpenDevice", ret));
        }
        // From here on, any failure must close the device; the caller does that.
        self.set_enum_by_string("PixelFormat", "Mono8")?;
        self.set_enum_by_string("ExposureAuto", "Off")?;
        self.set_enum_by_string("GainAuto", "Off")?;
        self.set_enum_by_string("AcquisitionMode", "Continuous")?;
        self.set_enum_by_string("TriggerMode", "On")?;
        self.set_enum_by_string("TriggerSource", "Software")?;
        if self.id == CameraId::TopMark {
            // GigE packet size from the NIC MTU; best-effort — the SDK default
            // applies if the query fails (docs/camera-integration.md: this host's
            // NIC cannot do jumbo frames, MTU 1500).
            let pkt = unsafe { (api.get_optimal_packet_size)(self.handle) };
            if pkt > 0 {
                let _ = self.set_int("GevSCPSPacketSize", u32::try_from(pkt).unwrap_or(1500));
            }
        }
        let ret = unsafe { (api.start_grabbing)(self.handle) };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_StartGrabbing", ret));
        }
        // Deterministic starting point for the exposure/gain loops.
        self.apply_exposure_us(3_000.0)?;
        self.apply_gain_db(0.0)?;
        Ok(())
    }

    /// Apply an exposure time, updating the cached value on success.
    fn apply_exposure_us(&mut self, exposure_us: f64) -> Result<(), MvsError> {
        if !exposure_us.is_finite() || exposure_us <= 0.0 {
            return Err(MvsError::InvalidParameter("exposure_us must be finite and > 0"));
        }
        #[allow(clippy::cast_possible_truncation)]
        self.set_float("ExposureTime", exposure_us as f32)?;
        self.exposure_us = exposure_us;
        Ok(())
    }

    /// Apply a gain, updating the cached value on success.
    fn apply_gain_db(&mut self, gain_db: f64) -> Result<(), MvsError> {
        if !gain_db.is_finite() || gain_db < 0.0 {
            return Err(MvsError::InvalidParameter("gain_db must be finite and >= 0"));
        }
        #[allow(clippy::cast_possible_truncation)]
        self.set_float("Gain", gain_db as f32)?;
        self.gain_db = gain_db;
        Ok(())
    }

    /// `MV_CC_SetEnumValueByString(handle, key, value)`.
    fn set_enum_by_string(&self, key: &str, value: &str) -> Result<(), MvsError> {
        let key = CString::new(key).map_err(|_| MvsError::InvalidParameter("enum key"))?;
        let value = CString::new(value).map_err(|_| MvsError::InvalidParameter("enum value"))?;
        let ret = unsafe {
            (self.lib.api.set_enum_value_by_string)(self.handle, key.as_ptr(), value.as_ptr())
        };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_SetEnumValueByString", ret));
        }
        Ok(())
    }

    /// `MV_CC_SetIntValue(handle, key, value)`.
    fn set_int(&self, key: &str, value: u32) -> Result<(), MvsError> {
        let key = CString::new(key).map_err(|_| MvsError::InvalidParameter("int key"))?;
        let ret = unsafe { (self.lib.api.set_int_value)(self.handle, key.as_ptr(), value) };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_SetIntValue", ret));
        }
        Ok(())
    }

    /// `MV_CC_SetFloatValue(handle, key, value)`.
    fn set_float(&self, key: &str, value: f32) -> Result<(), MvsError> {
        let key = CString::new(key).map_err(|_| MvsError::InvalidParameter("float key"))?;
        let ret = unsafe { (self.lib.api.set_float_value)(self.handle, key.as_ptr(), value) };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_SetFloatValue", ret));
        }
        Ok(())
    }
}

impl PixelCamera for MvsCamera {
    fn id(&self) -> CameraId {
        self.id
    }

    fn set_exposure_us(&mut self, exposure_us: f64) -> Result<(), CameraError> {
        self.apply_exposure_us(exposure_us).map_err(CameraError::from)
    }

    fn set_gain_db(&mut self, gain_db: f64) -> Result<(), CameraError> {
        self.apply_gain_db(gain_db).map_err(CameraError::from)
    }

    fn grab_fresh_frame(
        &mut self,
        discard_stale: usize,
        now: TimePoint,
    ) -> Result<GrayFrame, CameraError> {
        let api = &self.lib.api;
        let started = Instant::now();

        if discard_stale > 0 {
            let ret = unsafe { (api.clear_image_buffer)(self.handle) };
            if ret != MV_OK {
                return Err(MvsError::SdkCall("MV_CC_ClearImageBuffer", ret).into());
            }
        }

        let trigger =
            CString::new("TriggerSoftware").map_err(|_| MvsError::InvalidParameter("trigger"))?;
        let ret = unsafe { (api.set_command_value)(self.handle, trigger.as_ptr()) };
        if ret != MV_OK {
            return Err(MvsError::SdkCall("MV_CC_SetCommandValue(TriggerSoftware)", ret).into());
        }

        let mut out = MvFrameOut::new();
        let ret = unsafe { (api.get_image_buffer)(self.handle, &mut out, GRAB_TIMEOUT_MS) };
        if ret != MV_OK {
            if ret == MV_E_NODATA {
                return Err(CameraError::Timeout);
            }
            return Err(MvsError::SdkCall("MV_CC_GetImageBuffer", ret).into());
        }

        let info = out.st_frame_info;
        if info.en_pixel_type != PIXEL_TYPE_MONO8 {
            unsafe { (api.free_image_buffer)(self.handle, &mut out) };
            return Err(MvsError::BadFrame(format!(
                "expected Mono8 (0x{:08x}), got pixel type 0x{:08x}",
                PIXEL_TYPE_MONO8, info.en_pixel_type
            ))
            .into());
        }
        let (w, h) = (u32::from(info.n_width), u32::from(info.n_height));
        let expected =
            usize::try_from(w).ok().and_then(|w| w.checked_mul(usize::try_from(h).ok()?));
        let len = usize::try_from(info.n_frame_len).unwrap_or(usize::MAX);
        // A frame larger than any sensor on this machine is corruption, not a
        // frame — refuse it before allocating.
        if len > 64 * 1024 * 1024 || expected != Some(len) {
            unsafe { (api.free_image_buffer)(self.handle, &mut out) };
            return Err(MvsError::BadFrame(format!(
                "frame length {} does not match {w}x{h} Mono8",
                info.n_frame_len
            ))
            .into());
        }
        let mut pixels = vec![0u8; len];
        if !out.p_buf_addr.is_null() {
            unsafe {
                std::ptr::copy_nonoverlapping(out.p_buf_addr, pixels.as_mut_ptr(), len);
            }
        }
        // The pixels are copied; releasing the SDK buffer afterwards is safe.
        unsafe { (api.free_image_buffer)(self.handle, &mut out) };

        let ready_at = now
            + DurationNs::from_millis(
                u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
            );
        let handle = FrameHandle {
            camera: self.id,
            frame_id: u64::from(info.n_frame_num),
            triggered_at: now,
            ready_at,
            width_px: w,
            height_px: h,
        };
        GrayFrame::new(handle, pixels)
            .ok_or_else(|| MvsError::BadFrame("GrayFrame rejected dimensions".to_owned()).into())
    }
}

impl Camera for MvsCamera {
    fn id(&self) -> CameraId {
        self.id
    }

    fn trigger_and_grab(&mut self, now: TimePoint) -> Result<FrameHandle, CameraError> {
        self.grab_fresh_frame(0, now).map(|frame| frame.handle)
    }
}

impl Drop for MvsCamera {
    fn drop(&mut self) {
        // Best-effort teardown; never panic from Drop.
        let api = &self.lib.api;
        unsafe {
            (api.stop_grabbing)(self.handle);
            (api.close_device)(self.handle);
            (api.destroy_handle)(self.handle);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sys::MV_GIGE_DEVICE;

    #[test]
    fn sdk_missing_is_loud() {
        // No MVS SDK on this host: opening must fail with the searched paths named,
        // never silently, never with a half-opened camera.
        let err = match MvsCamera::open_top() {
            Ok(_) => panic!("opened an MVS camera with no SDK present"),
            Err(e) => e,
        };
        let msg = err.to_string();
        assert!(msg.contains("MVS SDK not found"), "{msg}");
        assert!(msg.contains("/opt/MVS/lib/64/libMvCameraControl.so"), "{msg}");
    }

    #[test]
    fn error_codes_are_stable() {
        assert_eq!(MV_OK, 0);
        assert_eq!(MV_E_NODATA, 0x8000_0006u32 as i32);
        assert_eq!(PIXEL_TYPE_MONO8, 0x0108_0001);
        assert_eq!(MV_GIGE_DEVICE, 0x0000_0001);
        assert_eq!(MV_ALL_DEVICES, 0x0000_0003);
    }
}
