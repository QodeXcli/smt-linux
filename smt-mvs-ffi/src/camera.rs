//! The safe wrapper: enumerate, open, stream, and hand out JPEG frames.
//!
//! Every `unsafe` block in this file carries a `// SAFETY:` note stating which
//! precondition of the call it is discharging. There are no other `unsafe` blocks in this
//! crate outside `raw`'s declarations.
//!
//! ## ⚠⚠ Safety residuals, restated because this is a camera on a live machine
//!
//! `SafetyResidual::AS_BUILT` is unchanged by this file: **single-channel safety wiring,
//! no external device monitoring, no guard interlock**, and **the E-stop needs a person**
//! — nothing stops this machine automatically except software that may itself have
//! failed. A camera adds no safety function and removes none.
//!
//! What it does add is an input to `smt_vision::pipeline::align`, whose correction moves
//! a real gantry. Three refusals here exist for that reason and must not be relaxed for
//! tidiness:
//!
//! 1. A frame with `n_lost_packet != 0` is **discarded**, not shown
//!    ([`MvsError::FrameIncomplete`]). A torn frame read as whole puts a fiducial in the
//!    wrong place.
//! 2. A frame whose `p_buf_addr` is null or whose `n_frame_len` is zero is a failed grab
//!    even if the SDK returned `MV_OK`.
//! 3. [`MvsCamera::open_by_serial`] binds a pane to a **serial number**, never to an
//!    enumeration index. Index order is not stable across a reboot, and the top-mark and
//!    bottom-component cameras swapped would invert every correction.
//! 4. A frame larger than the encoder can express is **refused**
//!    ([`MvsError::FrameTooLargeToEncode`]), never narrowed into a `u16`. A wrapped width
//!    yields a well-formed picture of the wrong thing.

use core::ffi::c_char;
use core::ptr;
use std::ffi::CString;

use crate::device::{MvsDevice, Transport};
use crate::error::{MvsError, MV_OK};
use crate::pixel::PixelFormat;
use crate::raw;
use crate::types::{
    MvCcDeviceInfo, MvCcDeviceInfoList, MvFrameOut, MvHandle, MvSaveImageParamEx,
    MV_ACCESS_EXCLUSIVE, MV_GIGE_DEVICE, MV_IMAGE_JPEG, MV_USB_DEVICE,
};

/// A NUL-padded C char array as a Rust `String`, stopping at the first NUL.
fn fixed_string(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(bytes.get(..end).unwrap_or(&[])).into_owned()
}

/// The SDK's version, as `major.minor.build`.
///
/// This is the one call that proves `MvCameraControl.dll` loaded and answered. It opens
/// nothing and touches no camera.
#[must_use]
pub fn sdk_version() -> String {
    // SAFETY: no arguments, no pointers, no handle. The only precondition is that the
    // library loaded, which is what calling it establishes.
    let v = unsafe { raw::MV_CC_GetSDKVersion() };
    format!("{}.{}.{}.{}", (v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF)
}

/// Enumerate every GigE and USB3 Hikvision camera the host can see.
///
/// # Errors
/// [`MvsError::SdkCall`] if `MV_CC_EnumDevices` fails. An empty list is **not** an error
/// here — the caller decides whether zero cameras is a problem, because the console wants
/// to report "none found" as a pane reason rather than as a crash.
pub fn enumerate() -> Result<Vec<MvsDevice>, MvsError> {
    let mut list = MvCcDeviceInfoList::default();
    // SAFETY: `list` is a fully initialised, correctly sized MV_CC_DEVICE_INFO_LIST (its
    // layout is checked by types::tests) and is exclusively borrowed for this call. The
    // SDK writes n_device_num and up to MV_MAX_DEVICE_NUM pointers into it.
    let rc = unsafe { raw::MV_CC_EnumDevices(MV_GIGE_DEVICE | MV_USB_DEVICE, &mut list) };
    if rc != MV_OK {
        return Err(MvsError::from_code("MV_CC_EnumDevices", rc));
    }

    let found = (list.n_device_num as usize).min(crate::types::MV_MAX_DEVICE_NUM);
    let mut out = Vec::with_capacity(found);
    for index in 0..found {
        let Some(&p) = list.p_device_info.get(index) else { break };
        if p.is_null() {
            continue;
        }
        // SAFETY: the SDK reported this slot as filled and the pointer is non-null. It
        // points at an MV_CC_DEVICE_INFO owned by the SDK and valid until the next
        // enumeration on this thread; nothing between here and the copy enumerates again.
        let info: &MvCcDeviceInfo = unsafe { &*p };
        let device = match info.n_tlayer_type {
            MV_GIGE_DEVICE => {
                // SAFETY: n_tlayer_type says the GigE arm is the live one. Every arm of
                // the union is plain bytes with no invalid representation, so reading the
                // arm the transport type names is sound.
                let g = unsafe { info.special_info.st_gige_info };
                let ip = g.n_current_ip;
                MvsDevice {
                    index,
                    transport: Transport::Gige,
                    model: fixed_string(&g.ch_model_name),
                    serial: fixed_string(&g.ch_serial_number),
                    user_defined_name: fixed_string(&g.ch_user_defined_name),
                    ip: Some(format!(
                        "{}.{}.{}.{}",
                        (ip >> 24) & 0xFF,
                        (ip >> 16) & 0xFF,
                        (ip >> 8) & 0xFF,
                        ip & 0xFF
                    )),
                }
            }
            MV_USB_DEVICE => {
                // SAFETY: as above, for the USB3 arm.
                let u = unsafe { info.special_info.st_usb3v_info };
                MvsDevice {
                    index,
                    transport: Transport::Usb3,
                    model: fixed_string(&u.ch_model_name),
                    serial: fixed_string(&u.ch_serial_number),
                    user_defined_name: fixed_string(&u.ch_user_defined_name),
                    ip: None,
                }
            }
            other => MvsDevice {
                // ⚠ A transport this project did not transcribe. Its name fields are
                // reported as unknown rather than read out of an arm that may not be the
                // live one — a wrong model string would be worse than none.
                index,
                transport: Transport::Other(other),
                model: String::new(),
                serial: String::new(),
                user_defined_name: String::new(),
                ip: None,
            },
        };
        out.push(device);
    }
    Ok(out)
}

/// An opened, streaming camera.
///
/// `Drop` stops grabbing, closes the device and destroys the handle, in that order — the
/// order `MvCameraControl.h` requires. Leaving a camera open holds it exclusively and the
/// next process to ask for it gets `MV_E_DEV_ACCESS_DENIED`.
#[derive(Debug)]
pub struct MvsCamera {
    handle: MvHandle,
    device: MvsDevice,
    grabbing: bool,
    /// Reused across frames so a live view does not allocate megabytes per frame.
    encode_buffer: Vec<u8>,
    /// The stream packet size this crate applied, when it applied one. GigE only.
    packet_size: Option<i64>,
    /// Why it did not, when it did not — reported rather than dropped.
    packet_size_note: Option<String>,
}

// SAFETY: the handle is an SDK-owned opaque pointer, not shared Rust state, and
// `MvsCamera` owns it exclusively — nothing else in this process holds a copy, because
// the only way to obtain one is `open_by_serial`, which hands ownership to the returned
// value, and `Drop` destroys it. The SDK's documented restriction is that one handle is
// not used concurrently from two threads; `&mut self` on every method that touches it,
// plus the absence of `Sync`, is what enforces that. `Send` is needed because the console
// serves each stream from its own thread.
unsafe impl Send for MvsCamera {}

impl MvsCamera {
    /// JPEG quality. The header's valid range is `(50, 99]`; 80 is a live view, not an
    /// archive — the evidence record stores the correction, not the picture.
    pub const JPEG_QUALITY: u32 = 80;

    /// Bayer interpolation: 1 is the SDK's balanced method. 0 is faster and visibly
    /// worse at a fiducial edge; 2 is slower than a live view's frame interval.
    pub const BAYER_METHOD: u32 = 1;

    /// The largest side `MV_CC_SaveImageEx2` will encode as JPEG, from
    /// `MvCameraControl.h` line 2689: *"JPEG格式最大支持宽高为65500"*.
    ///
    /// ⚠ A limit of the encoder, not of this crate, and it is **enforced rather than
    /// worked around** — see `grab_jpeg`.
    pub const MAX_JPEG_SIDE_PX: u32 = 65_500;

    /// Open the camera with the given serial number and start streaming.
    ///
    /// ⚠ By serial, never by index. Enumeration order is not stable across a reboot, and
    /// this machine's two cameras point in opposite directions: swapping them would
    /// invert every placement correction, which no gate downstream would catch.
    ///
    /// # Errors
    /// - [`MvsError::SerialNotFound`] listing what was actually present.
    /// - [`MvsError::SdkCall`] naming the entry point that failed.
    pub fn open_by_serial(serial: &str) -> Result<Self, MvsError> {
        let devices = enumerate()?;
        if devices.is_empty() {
            return Err(MvsError::NoCameraFound);
        }
        let Some(device) = devices.iter().find(|d| d.serial == serial).cloned() else {
            return Err(MvsError::SerialNotFound {
                wanted: serial.to_owned(),
                found: devices.iter().map(|d| d.serial.clone()).collect(),
            });
        };

        // The enumeration above is the one whose pointers we need, and they are only
        // valid until the next enumeration — so re-enumerate into a list we hold for the
        // whole of CreateHandle rather than reusing the borrowed copy above.
        let mut list = MvCcDeviceInfoList::default();
        // SAFETY: as in `enumerate`.
        let rc = unsafe { raw::MV_CC_EnumDevices(MV_GIGE_DEVICE | MV_USB_DEVICE, &mut list) };
        if rc != MV_OK {
            return Err(MvsError::from_code("MV_CC_EnumDevices", rc));
        }
        let Some(&info_ptr) = list.p_device_info.get(device.index) else {
            return Err(MvsError::SerialNotFound {
                wanted: serial.to_owned(),
                found: devices.iter().map(|d| d.serial.clone()).collect(),
            });
        };
        if info_ptr.is_null() {
            return Err(MvsError::SerialNotFound {
                wanted: serial.to_owned(),
                found: devices.iter().map(|d| d.serial.clone()).collect(),
            });
        }

        let mut handle: MvHandle = ptr::null_mut();
        // SAFETY: `info_ptr` is a non-null SDK-owned MV_CC_DEVICE_INFO from the
        // enumeration immediately above, which nothing has invalidated; `handle` is a
        // live local the SDK writes once.
        let rc = unsafe { raw::MV_CC_CreateHandle(&mut handle as *mut MvHandle, info_ptr) };
        if rc != MV_OK {
            return Err(MvsError::from_code("MV_CC_CreateHandle", rc));
        }

        let mut cam = MvsCamera {
            handle,
            device,
            grabbing: false,
            encode_buffer: Vec::new(),
            packet_size: None,
            packet_size_note: None,
        };

        // From here on every failure must still destroy the handle, which `Drop` does —
        // so each `?` below is safe to take.
        cam.check("MV_CC_OpenDevice", {
            // SAFETY: `handle` was created above and has not been destroyed. Exclusive
            // access, switchover key 0 — the header's own defaults for the C++ overload.
            unsafe { raw::MV_CC_OpenDevice(cam.handle, MV_ACCESS_EXCLUSIVE, 0) }
        })?;

        // A live view is continuous, so the hardware/software trigger is off. This is a
        // camera setting, not a motion command: nothing on the machine moves because of
        // it, and the console's own gate still governs anything that does.
        cam.set_enum("TriggerMode", "Off")?;

        // ⚠ This machine's two cameras are not the same kind — one GigE, one USB (owner,
        // 2026-10-05). A GigE camera left on a default stream packet size drops packets on
        // a busy or jumbo-capable link, `grab_jpeg` correctly discards a torn frame, and
        // the operator sees a pane that is simply black with no stated cause. So the
        // packet size is tuned here, between OpenDevice and StartGrabbing, which is the
        // window the header requires. Non-fatal by design: a camera that streams at the
        // default is worth having, so the failure is recorded and reported, not raised.
        cam.tune_stream_packet_size();

        cam.check("MV_CC_StartGrabbing", {
            // SAFETY: the device is open and no stream is running.
            unsafe { raw::MV_CC_StartGrabbing(cam.handle) }
        })?;
        cam.grabbing = true;
        Ok(cam)
    }

    /// Which camera this is.
    #[must_use]
    pub fn device(&self) -> &MvsDevice {
        &self.device
    }

    /// The stream packet size this crate applied, if any. GigE only.
    #[must_use]
    pub fn packet_size(&self) -> Option<i64> {
        self.packet_size
    }

    /// Why no packet size was applied, when there is a reason worth reporting.
    ///
    /// `None` on a camera where the question does not arise (USB3), and `None` on a GigE
    /// camera that was tuned successfully.
    #[must_use]
    pub fn packet_size_note(&self) -> Option<&str> {
        self.packet_size_note.as_deref()
    }

    /// Ask the SDK for this link's best stream packet size and apply it.
    ///
    /// ⚠ GigE only — the header states `MV_CC_GetOptimalPacketSize` is unsupported on USB3
    /// Vision and CameraLink. ⚠ Must run after `MV_CC_OpenDevice` and before
    /// `MV_CC_StartGrabbing`.
    ///
    /// Deliberately returns nothing and cannot fail the open: a camera streaming at its
    /// default packet size is worth having, and the alternative — refusing to open a
    /// working camera because an optimisation did not apply — would cost the operator a
    /// picture to gain nothing.
    fn tune_stream_packet_size(&mut self) {
        if !self.device.transport.tunes_stream_packet_size() {
            return;
        }
        // SAFETY: the device is open and not yet streaming, which is the window the header
        // requires. No pointer is passed.
        let rc = unsafe { raw::MV_CC_GetOptimalPacketSize(self.handle) };
        // ⚠ A positive return is the packet size, not a status — see `raw`. An error has
        // the top bit set and so is negative here.
        if rc <= 0 {
            self.packet_size_note = Some(format!(
                "could not read the optimal GigE packet size ({}); the camera keeps its own \
                 default, which can lose packets on a busy link",
                crate::error::describe_code(rc)
            ));
            return;
        }
        let size = i64::from(rc);
        match self.set_int("GevSCPSPacketSize", size) {
            Ok(()) => self.packet_size = Some(size),
            Err(e) => {
                self.packet_size_note = Some(format!(
                    "the optimal GigE packet size is {size} but it could not be applied \
                     ({e}); the camera keeps its own default"
                ));
            }
        }
    }

    /// Turn a non-`MV_OK` return into a named error.
    fn check(&self, call: &'static str, rc: i32) -> Result<(), MvsError> {
        if rc == MV_OK {
            Ok(())
        } else {
            Err(MvsError::from_code(call, rc))
        }
    }

    /// Set a GenICam enumeration node by its symbolic name.
    ///
    /// # Errors
    /// [`MvsError::NotCString`] if either string holds an interior NUL, or
    /// [`MvsError::SdkCall`].
    pub fn set_enum(&mut self, key: &str, value: &str) -> Result<(), MvsError> {
        let k = CString::new(key).map_err(|_| MvsError::NotCString { what: "node name" })?;
        let v = CString::new(value).map_err(|_| MvsError::NotCString { what: "node value" })?;
        // SAFETY: both pointers are NUL-terminated and outlive the call; the handle is
        // open. The SDK reads both and writes nothing through them.
        let rc = unsafe {
            raw::MV_CC_SetEnumValueByString(
                self.handle,
                k.as_ptr().cast::<c_char>(),
                v.as_ptr().cast::<c_char>(),
            )
        };
        self.check("MV_CC_SetEnumValueByString", rc)
    }

    /// Set a 64-bit GenICam integer node.
    ///
    /// # Errors
    /// [`MvsError::NotCString`] or [`MvsError::SdkCall`].
    pub fn set_int(&mut self, key: &str, value: i64) -> Result<(), MvsError> {
        let k = CString::new(key).map_err(|_| MvsError::NotCString { what: "node name" })?;
        // SAFETY: as `set_enum`.
        let rc =
            unsafe { raw::MV_CC_SetIntValueEx(self.handle, k.as_ptr().cast::<c_char>(), value) };
        self.check("MV_CC_SetIntValueEx", rc)
    }

    /// Execute a GenICam command node, e.g. `"TriggerSoftware"`.
    ///
    /// # Errors
    /// [`MvsError::NotCString`] or [`MvsError::SdkCall`].
    pub fn execute_command(&mut self, key: &str) -> Result<(), MvsError> {
        let k = CString::new(key).map_err(|_| MvsError::NotCString { what: "node name" })?;
        // SAFETY: as `set_enum`.
        let rc = unsafe { raw::MV_CC_SetCommandValue(self.handle, k.as_ptr().cast::<c_char>()) };
        self.check("MV_CC_SetCommandValue", rc)
    }

    /// Take the next frame and return it as JPEG bytes, with its dimensions.
    ///
    /// The SDK's own encoder produces the JPEG, which is why no image-encoder dependency
    /// is added to this workspace.
    ///
    /// # Errors
    /// - [`MvsError::SdkCall`] on a timeout (`MV_E_NODATA`) or any other SDK failure.
    /// - [`MvsError::FrameIncomplete`] when the SDK reports lost packets. ⚠ The frame is
    ///   freed and discarded; it is never shown. See the module note.
    pub fn grab_jpeg(&mut self, timeout_ms: u32) -> Result<(Vec<u8>, u32, u32), MvsError> {
        let mut frame = MvFrameOut::default();
        // SAFETY: `frame` is a fully initialised MV_FRAME_OUT of the header's own layout
        // (checked in types::tests), exclusively borrowed; the handle is open and
        // streaming.
        let rc = unsafe { raw::MV_CC_GetImageBuffer(self.handle, &mut frame, timeout_ms) };
        if rc != MV_OK {
            return Err(MvsError::from_code("MV_CC_GetImageBuffer", rc));
        }

        // From here the frame is borrowed from the SDK and must be returned exactly once,
        // on every path. `finish` is called before each return below.
        let result = self.encode_borrowed_frame(&mut frame);

        // SAFETY: `frame` was filled by a successful MV_CC_GetImageBuffer on this same
        // handle and has not been freed. This is the single matching free.
        let free_rc = unsafe { raw::MV_CC_FreeImageBuffer(self.handle, &mut frame) };

        let out = result?;
        // A failed free is reported rather than ignored: with the default node count of
        // one, an unreturned buffer stops the stream after this frame, so silently
        // continuing would show one picture and then freeze on it.
        self.check("MV_CC_FreeImageBuffer", free_rc)?;
        Ok(out)
    }

    /// Encode a frame that is currently borrowed from the SDK. Does not free it.
    fn encode_borrowed_frame(
        &mut self,
        frame: &mut MvFrameOut,
    ) -> Result<(Vec<u8>, u32, u32), MvsError> {
        let info = &frame.st_frame_info;

        // ⚠ Refusal 1: a torn frame is discarded rather than shown.
        if info.n_lost_packet != 0 {
            return Err(MvsError::FrameIncomplete { lost_packets: info.n_lost_packet });
        }
        // ⚠ Refusal 2: MV_OK with nothing in it is a failed grab, not an empty picture.
        if frame.p_buf_addr.is_null() || info.n_frame_len == 0 {
            return Err(MvsError::SdkCall {
                call: "MV_CC_GetImageBuffer",
                code: MV_OK,
                meaning: "returned success with no payload: no buffer or a zero length".to_owned(),
            });
        }

        // The extended fields carry the real size for images wider than a u16; prefer
        // them when set, exactly as the header intends.
        let width =
            if info.n_extend_width != 0 { info.n_extend_width } else { u32::from(info.n_width) };
        let height =
            if info.n_extend_height != 0 { info.n_extend_height } else { u32::from(info.n_height) };
        if width == 0 || height == 0 {
            return Err(MvsError::SdkCall {
                call: "MV_CC_GetImageBuffer",
                code: MV_OK,
                meaning: format!("returned a frame of {width}x{height} pixels"),
            });
        }

        let format = PixelFormat(info.en_pixel_type);
        let needed = format.encode_buffer_bytes(width, height);
        if self.encode_buffer.len() < needed {
            self.encode_buffer.resize(needed, 0);
        }

        // ⚠⚠ Refusal 3: an image this encoder cannot express is refused, never trimmed.
        // `MV_CC_SaveImageEx2` takes `unsigned short` dimensions and the header caps JPEG
        // at 65 500 px per side (`MvCameraControl.h` line 2689). Narrowing 70 000 to a
        // u16 would wrap to 4464 and the SDK would return a *correctly encoded picture of
        // the wrong thing* — a well-formed frame whose fiducial is nowhere near where the
        // geometry will look for it. Both cameras on this machine are 2448x2048, so this
        // cannot fire today; it is here because the quiet version of it is unsurvivable.
        if width > Self::MAX_JPEG_SIDE_PX || height > Self::MAX_JPEG_SIDE_PX {
            return Err(MvsError::FrameTooLargeToEncode {
                width,
                height,
                limit: Self::MAX_JPEG_SIDE_PX,
            });
        }
        // Lossless after the check above, which is what makes the casts honest.
        let (narrow_width, narrow_height) = match (u16::try_from(width), u16::try_from(height)) {
            (Ok(w), Ok(h)) => (w, h),
            _ => {
                return Err(MvsError::FrameTooLargeToEncode {
                    width,
                    height,
                    limit: Self::MAX_JPEG_SIDE_PX,
                })
            }
        };

        let mut param = MvSaveImageParamEx {
            p_data: frame.p_buf_addr,
            n_data_len: info.n_frame_len,
            en_pixel_type: info.en_pixel_type,
            n_width: narrow_width,
            n_height: narrow_height,
            p_image_buffer: self.encode_buffer.as_mut_ptr(),
            n_image_len: 0,
            n_buffer_size: u32::try_from(self.encode_buffer.len()).unwrap_or(u32::MAX),
            en_image_type: MV_IMAGE_JPEG,
            n_jpg_quality: Self::JPEG_QUALITY,
            i_method_value: Self::BAYER_METHOD,
            n_reserved: [0; 3],
        };

        // SAFETY: `p_data` is the SDK's own buffer for this frame, valid for
        // `n_data_len` bytes until the matching FreeImageBuffer, which has not happened
        // yet. `p_image_buffer` points at `n_buffer_size` bytes of a Vec this method
        // exclusively borrows and does not reallocate while the call is in flight. The
        // param struct's layout is the header's, checked in types::tests.
        let rc = unsafe { raw::MV_CC_SaveImageEx2(self.handle, &mut param) };
        if rc != MV_OK {
            return Err(MvsError::from_code("MV_CC_SaveImageEx2", rc));
        }
        let len = param.n_image_len as usize;
        if len == 0 || len > self.encode_buffer.len() {
            return Err(MvsError::SdkCall {
                call: "MV_CC_SaveImageEx3",
                code: MV_OK,
                meaning: format!(
                    "reported {len} encoded bytes into a {}-byte buffer",
                    self.encode_buffer.len()
                ),
            });
        }
        let jpeg = self.encode_buffer.get(..len).unwrap_or(&[]).to_vec();
        Ok((jpeg, width, height))
    }
}

/// `MV_SAVE_IMAGE_PARAM_EX3` documents `nJpgQuality` as valid in `(50, 99]`. Checked at
/// compile time rather than in a test: an out-of-range quality is `MV_E_PARAMETER` on
/// every frame, which shows up as a camera pane that never produces a picture.
const _: () = assert!(MvsCamera::JPEG_QUALITY > 50 && MvsCamera::JPEG_QUALITY <= 99);

impl Drop for MvsCamera {
    fn drop(&mut self) {
        if self.handle.is_null() {
            return;
        }
        if self.grabbing {
            // SAFETY: the handle is open and streaming; this is the documented order.
            unsafe { raw::MV_CC_StopGrabbing(self.handle) };
        }
        // SAFETY: the handle was opened in `open_by_serial` and is closed exactly once.
        unsafe { raw::MV_CC_CloseDevice(self.handle) };
        // SAFETY: the handle was created in `open_by_serial` and is destroyed exactly
        // once; nothing uses it after this.
        unsafe { raw::MV_CC_DestroyHandle(self.handle) };
        self.handle = ptr::null_mut();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // These run on a Windows host with the SDK present. They are deliberately the checks
    // that do not need a camera; anything that does belongs in `smt mvs-probe`, which is
    // run against the machine.

    #[test]
    fn a_nul_padded_field_stops_at_its_first_nul() {
        let mut buf = [0u8; 16];
        buf.get_mut(..3).expect("fits").copy_from_slice(b"DA1");
        assert_eq!(fixed_string(&buf), "DA1");
    }

    #[test]
    fn a_field_with_no_nul_at_all_is_read_whole_rather_than_overrun() {
        let buf = [b'X'; 16];
        assert_eq!(fixed_string(&buf), "X".repeat(16));
    }
}
