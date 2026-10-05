//! The structs that cross the boundary, transcribed from `CameraParams.h`.
//!
//! ## ✓ Where every layout here comes from — the headers, 2026-10-05
//!
//! `docs/MOTION-CONTROLLER-SELECTION.md` §14 — *"Do not reconstruct signatures from
//! `nm`. The headers, or nothing."* — was written about the motion controller, and
//! `docs/hikvision-sdk-findings.md` applied it to this SDK: the owner's
//! `libMvCameraControl.so.4.8.2.1` carries all 308 entry points and **no type
//! information at all**, so no struct could be written from it. The owner then supplied
//! the headers themselves. Each item below carries its line in `CameraParams.h`.
//!
//! ⚠ A wrong field offset here is not a clean failure. `MvFrameOut`'s `p_buf_addr` is a
//! pointer the SDK writes and this crate dereferences for `n_frame_len` bytes; an offset
//! that is wrong by four reads a length from the wrong place. So the layouts are checked
//! by this module's own tests against sizes computed from the header by hand, and those arithmetic
//! checks are part of the binding, not decoration.
//!
//! ## ⚠⚠ Safety, because this is a camera on a machine that places parts
//!
//! A frame from here feeds `smt_vision::pipeline::align`, whose output **shifts where a
//! part is placed on a real gantry**, and no safety function catches a wrong shift — the
//! E-stop stops motion, not arithmetic. `SafetyResidual::AS_BUILT` is unchanged by this
//! crate: single-channel safety wiring, no external device monitoring, no guard
//! interlock, and **the E-stop needs a person**. What this crate adds is a picture; it
//! adds no authority. A correction stays non-authoritative until the per-camera scale is
//! validated, which `smt_vision::calibration` enforces and this crate cannot bypass.

use core::ffi::c_void;

/// `#define INFO_MAX_BUFFER_SIZE 64` — `CameraParams.h` line 46.
pub const INFO_MAX_BUFFER_SIZE: usize = 64;

/// `#define MV_MAX_DEVICE_NUM 256` — `CameraParams.h` line 208.
pub const MV_MAX_DEVICE_NUM: usize = 256;

/// `#define MV_GIGE_DEVICE 0x00000001` — `CameraParams.h` line 161.
pub const MV_GIGE_DEVICE: u32 = 0x0000_0001;

/// `#define MV_USB_DEVICE 0x00000004` — `CameraParams.h` line 163.
pub const MV_USB_DEVICE: u32 = 0x0000_0004;

/// `#define MV_ACCESS_Exclusive 1` — `CameraParams.h` line 315.
///
/// Exclusive control. The deliberate choice: two processes grabbing from one camera on a
/// placement machine would produce two different pictures of the same board, and only one
/// of them would be the one the gantry acted on.
pub const MV_ACCESS_EXCLUSIVE: u32 = 1;

/// `enum MV_SAVE_IAMGE_TYPE { MV_Image_Jpeg = 2 }` — `CameraParams.h` line 604.
///
/// (The header's own spelling of `IAMGE` is kept so this is greppable against it.)
pub const MV_IMAGE_JPEG: u32 = 2;

/// An opaque camera handle. `MV_CC_CreateHandle` produces one; `MV_CC_DestroyHandle`
/// consumes it. The header types it as a bare `void*` throughout.
pub type MvHandle = *mut c_void;

/// `MV_GIGE_DEVICE_INFO` — `CameraParams.h` lines 25–43.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MvGigeDeviceInfo {
    /// Which IP configuration options the device supports.
    pub n_ip_cfg_option: u32,
    /// Which one is in force.
    pub n_ip_cfg_current: u32,
    /// Current IPv4 address, host byte order as the SDK presents it.
    pub n_current_ip: u32,
    /// Current subnet mask.
    pub n_current_subnet_mask: u32,
    /// Default gateway.
    pub n_default_gateway: u32,
    /// Vendor, NUL-padded.
    pub ch_manufacturer_name: [u8; 32],
    /// Model, NUL-padded.
    pub ch_model_name: [u8; 32],
    /// Device firmware version, NUL-padded.
    pub ch_device_version: [u8; 32],
    /// Vendor-specific blob, NUL-padded.
    pub ch_manufacturer_specific_info: [u8; 48],
    /// Serial number, NUL-padded. This is how a pane is bound to a physical camera.
    pub ch_serial_number: [u8; 16],
    /// Operator-assigned name, NUL-padded.
    pub ch_user_defined_name: [u8; 16],
    /// Which host NIC the device was found through.
    pub n_net_export: u32,
    /// That NIC's IPv4 address.
    pub n_host_ip: u32,
    /// GenTL transport kind.
    pub n_gentl_type: u32,
    /// Multicast address, when streaming multicast.
    pub n_multicast_ip: u32,
    /// Multicast port.
    pub n_multicast_port: u32,
}

/// `MV_USB3_DEVICE_INFO` — `CameraParams.h` lines 49–70.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MvUsb3DeviceInfo {
    /// Control-in endpoint.
    pub ctrl_in_end_point: u8,
    /// Control-out endpoint.
    pub ctrl_out_end_point: u8,
    /// Stream endpoint.
    pub stream_end_point: u8,
    /// Event endpoint.
    pub event_end_point: u8,
    /// USB vendor id.
    pub id_vendor: u16,
    /// USB product id.
    pub id_product: u16,
    /// Device number on the bus.
    pub n_device_number: u32,
    /// Device GUID, NUL-padded.
    pub ch_device_guid: [u8; INFO_MAX_BUFFER_SIZE],
    /// Vendor, NUL-padded.
    pub ch_vendor_name: [u8; INFO_MAX_BUFFER_SIZE],
    /// Model, NUL-padded.
    pub ch_model_name: [u8; INFO_MAX_BUFFER_SIZE],
    /// Family, NUL-padded.
    pub ch_family_name: [u8; INFO_MAX_BUFFER_SIZE],
    /// Device version, NUL-padded.
    pub ch_device_version: [u8; INFO_MAX_BUFFER_SIZE],
    /// Vendor, NUL-padded.
    pub ch_manufacturer_name: [u8; INFO_MAX_BUFFER_SIZE],
    /// Serial number, NUL-padded.
    pub ch_serial_number: [u8; INFO_MAX_BUFFER_SIZE],
    /// Operator-assigned name, NUL-padded.
    pub ch_user_defined_name: [u8; INFO_MAX_BUFFER_SIZE],
    /// BCD USB version.
    pub n_bcd_usb: u32,
    /// Device address.
    pub n_device_address: u32,
    /// `unsigned int nReserved[2]`.
    pub n_reserved: [u32; 2],
}

/// The `SpecialInfo` union of `MV_CC_DEVICE_INFO` — `CameraParams.h` lines 185–195.
///
/// ⚠ Nine transport-specific structs share these bytes. Only the two this machine can
/// have are typed; `_sizing` is what makes the union the size the header gives it, which
/// is what fixes `MV_CC_DEVICE_INFO`'s own size.
///
/// The largest member is `MV_GENTL_VIR_DEVICE_INFO`: nine `char[64]` plus
/// `unsigned int nReserved[7]` = 576 + 28 = **604 bytes**, align 4. Reading the wrong
/// arm is not a memory error — every arm is plain bytes — but it is a wrong model name,
/// so [`MvCcDeviceInfo::n_tlayer_type`] decides which arm is read and nothing else may.
#[repr(C)]
#[derive(Clone, Copy)]
pub union MvSpecialInfo {
    /// Valid when `n_tlayer_type == MV_GIGE_DEVICE`.
    pub st_gige_info: MvGigeDeviceInfo,
    /// Valid when `n_tlayer_type == MV_USB_DEVICE`.
    pub st_usb3v_info: MvUsb3DeviceInfo,
    /// Not a transport: the byte array that gives the union the header's own size.
    pub _sizing: [u8; 604],
}

/// `MV_CC_DEVICE_INFO` — `CameraParams.h` lines 175–196.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MvCcDeviceInfo {
    /// Structure major version.
    pub n_major_ver: u16,
    /// Structure minor version.
    pub n_minor_ver: u16,
    /// MAC address, high half.
    pub n_mac_addr_high: u32,
    /// MAC address, low half.
    pub n_mac_addr_low: u32,
    /// Transport layer: [`MV_GIGE_DEVICE`], [`MV_USB_DEVICE`], or one of the others.
    pub n_tlayer_type: u32,
    /// Device-type detail.
    pub n_dev_type_info: u32,
    /// `unsigned int nReserved[3]`.
    pub n_reserved: [u32; 3],
    /// The transport-specific arm. Read it only according to `n_tlayer_type`.
    pub special_info: MvSpecialInfo,
}

/// `MV_CC_DEVICE_INFO_LIST` — `CameraParams.h` lines 211–216.
///
/// ⚠ The pointers are the SDK's own storage, not ours. They are valid until the next
/// enumeration on the same thread, which is why `camera::enumerate` copies
/// everything it needs out before returning.
#[repr(C)]
pub struct MvCcDeviceInfoList {
    /// How many of `p_device_info` the SDK filled in.
    pub n_device_num: u32,
    /// Up to 256 devices, SDK-owned.
    pub p_device_info: [*mut MvCcDeviceInfo; MV_MAX_DEVICE_NUM],
}

impl Default for MvCcDeviceInfoList {
    fn default() -> Self {
        MvCcDeviceInfoList {
            n_device_num: 0,
            p_device_info: [core::ptr::null_mut(); MV_MAX_DEVICE_NUM],
        }
    }
}

/// One of the header's `union { T* ptr; int64_t nAligning; }` members, as the eight bytes
/// it actually is.
///
/// Typing these as pointers would invite dereferencing them. Chunk data, sub-images and
/// the user pointer are all things this project does not read, so they are carried as an
/// opaque width that keeps every following field at its header offset.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct MvAligningUnion(pub i64);

/// `MV_FRAME_OUT_INFO_EX` — `CameraParams.h` lines 437–515. 256 bytes, align 8.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct MvFrameOutInfoEx {
    /// Image width in pixels.
    pub n_width: u16,
    /// Image height in pixels.
    pub n_height: u16,
    /// `enum MvGvspPixelType`, carried as the 4-byte value it is — see
    /// [`crate::pixel::PixelFormat`].
    pub en_pixel_type: u32,
    /// Device frame number.
    pub n_frame_num: u32,
    /// Device timestamp, high word.
    pub n_dev_time_stamp_high: u32,
    /// Device timestamp, low word.
    pub n_dev_time_stamp_low: u32,
    /// `unsigned int nReserved0`.
    pub n_reserved0: u32,
    /// Host timestamp as the SDK took it.
    pub n_host_time_stamp: i64,
    /// Payload length in bytes. ⚠ This is the length [`MvFrameOut::p_buf_addr`] is valid
    /// for, and the only length this crate may trust.
    pub n_frame_len: u32,
    /// IEEE-1588 second count.
    pub n_second_count: u32,
    /// Cycle count.
    pub n_cycle_count: u32,
    /// Cycle offset.
    pub n_cycle_offset: u32,
    /// Gain reported with the frame.
    pub f_gain: f32,
    /// Exposure time reported with the frame, µs.
    pub f_exposure_time: f32,
    /// Average brightness, when the chunk is enabled.
    pub n_average_brightness: u32,
    /// White-balance red.
    pub n_red: u32,
    /// White-balance green.
    pub n_green: u32,
    /// White-balance blue.
    pub n_blue: u32,
    /// Frame counter chunk.
    pub n_frame_counter: u32,
    /// Trigger index chunk.
    pub n_trigger_index: u32,
    /// Line-in state.
    pub n_input: u32,
    /// Line-out state.
    pub n_output: u32,
    /// ROI offset X.
    pub n_offset_x: u16,
    /// ROI offset Y.
    pub n_offset_y: u16,
    /// Chunk width.
    pub n_chunk_width: u16,
    /// Chunk height.
    pub n_chunk_height: u16,
    /// Packets lost on this frame. ⚠ Non-zero means the picture is incomplete; see
    /// `camera::MvsCamera::grab_jpeg`, which discards such a frame rather than showing it.
    pub n_lost_packet: u32,
    /// How many chunks were not parsed.
    pub n_unparsed_chunk_num: u32,
    /// `union UnparsedChunkList`.
    pub unparsed_chunk_list: MvAligningUnion,
    /// Extended width, for images wider than `u16`.
    pub n_extend_width: u32,
    /// Extended height.
    pub n_extend_height: u32,
    /// 64-bit payload length, for payloads above 4 GiB.
    pub n_frame_len_ex: u64,
    /// Extra payload type.
    pub n_extra_type: u32,
    /// Sub-image count, for multi-part payloads.
    pub n_sub_image_num: u32,
    /// `union SubImageList`.
    pub sub_image_list: MvAligningUnion,
    /// `union UserPtr`.
    pub user_ptr: MvAligningUnion,
    /// First-line encoder count.
    pub n_first_line_encoder_count: u32,
    /// Last-line encoder count.
    pub n_last_line_encoder_count: u32,
    /// Last-frame flag.
    pub n_last_frame_flag: u32,
    /// `unsigned int nReserved[23]`.
    pub n_reserved: [u32; 23],
}

/// `MV_FRAME_OUT` — `CameraParams.h` lines 518–525. 328 bytes, align 8.
#[repr(C)]
pub struct MvFrameOut {
    /// The SDK's buffer, valid for `st_frame_info.n_frame_len` bytes until
    /// `MV_CC_FreeImageBuffer` is called on this same struct.
    pub p_buf_addr: *mut u8,
    /// Everything known about the frame.
    pub st_frame_info: MvFrameOutInfoEx,
    /// `unsigned int nRes[16]`.
    pub n_res: [u32; 16],
}

impl Default for MvFrameOut {
    fn default() -> Self {
        MvFrameOut {
            p_buf_addr: core::ptr::null_mut(),
            st_frame_info: MvFrameOutInfoEx::default(),
            n_res: [0; 16],
        }
    }
}

/// `MV_SAVE_IMAGE_PARAM_EX` — `ObsoleteCamParams.h` lines 543–566. 64 bytes, align 8.
///
/// This is how a JPEG is produced without adding an image encoder to this workspace: the
/// SDK already contains one, and `MV_CC_SaveImageEx2` writes into a caller-owned buffer
/// rather than to a file.
///
/// ## ⚠ Why the older struct, and not [`MvSaveImageParamEx3`]
///
/// The owner supplied the machine's actual `MvCameraControl.dll` on 2026-10-05, and it is
/// an **older MVS build**: 135 `MV_CC_*` exports where the 4.8.2.1 library has 308, linked
/// against GenICam `VC120`. It does **not export `MV_CC_SaveImageEx3`**. With
/// `kind = "raw-dylib"` a missing import is resolved when the process loads, so declaring
/// `Ex3` would mean `smt.exe` refusing to start on the machine it is for.
///
/// `MV_CC_SaveImageEx2` is exported by **both** that DLL and the current library, so it is
/// what `raw` declares. The two structs are identical except that `n_width` and `n_height`
/// are `unsigned short` here and `unsigned int` in `EX3`.
///
/// ⚠ So this path caps an image at 65 535 px per side, and JPEG at 65 500
/// (`MvCameraControl.h` line 2689). Both are far above this machine's 2448×2048 cameras,
/// and `camera::MvsCamera::grab_jpeg` **refuses** a larger frame rather than truncating a
/// dimension — a silently halved width would be a correctly-encoded picture of the wrong
/// thing, which is the failure mode this crate exists to avoid.
#[repr(C)]
pub struct MvSaveImageParamEx {
    /// Input: the raw frame.
    pub p_data: *mut u8,
    /// Input: its length.
    pub n_data_len: u32,
    /// Input: its pixel format.
    pub en_pixel_type: u32,
    /// Input: width. ⚠ `unsigned short` — see the type note.
    pub n_width: u16,
    /// Input: height. ⚠ `unsigned short` — see the type note.
    pub n_height: u16,
    /// Output: caller-owned buffer the encoded image is written into.
    pub p_image_buffer: *mut u8,
    /// Output: how many bytes of it were written.
    pub n_image_len: u32,
    /// Input: how large that buffer is.
    pub n_buffer_size: u32,
    /// Input: output format — [`MV_IMAGE_JPEG`].
    pub en_image_type: u32,
    /// Input: JPEG quality, valid range `(50, 99]` per the header.
    pub n_jpg_quality: u32,
    /// Input: Bayer interpolation method (0 fast, 1 balanced, 2 best).
    pub i_method_value: u32,
    /// `unsigned int nReserved[3]`.
    pub n_reserved: [u32; 3],
}

/// `MV_SAVE_IMAGE_PARAM_EX3` — `CameraParams.h` lines 612–631. 64 bytes, align 8.
///
/// ⚠ **Declared but not used.** `MV_CC_SaveImageEx3` is absent from the `MvCameraControl.dll`
/// this machine has, so `raw` binds `MV_CC_SaveImageEx2` and [`MvSaveImageParamEx`] instead;
/// see that type for why. This layout is kept, and its size checked, so that moving to `Ex3`
/// on a newer MVS runtime is one declaration and one struct swap rather than a fresh read of
/// the header. It is the form to prefer once the runtime is known to export it: `nWidth` and
/// `nHeight` are `unsigned int`, so there is no dimension cap.
#[repr(C)]
pub struct MvSaveImageParamEx3 {
    /// Input: the raw frame.
    pub p_data: *mut u8,
    /// Input: its length.
    pub n_data_len: u32,
    /// Input: its pixel format.
    pub en_pixel_type: u32,
    /// Input: width.
    pub n_width: u32,
    /// Input: height.
    pub n_height: u32,
    /// Output: caller-owned buffer the encoded image is written into.
    pub p_image_buffer: *mut u8,
    /// Output: how many bytes of it were written.
    pub n_image_len: u32,
    /// Input: how large that buffer is.
    pub n_buffer_size: u32,
    /// Input: output format — [`MV_IMAGE_JPEG`].
    pub en_image_type: u32,
    /// Input: JPEG quality, valid range `(50, 99]` per the header.
    pub n_jpg_quality: u32,
    /// Input: Bayer interpolation method (0 fast, 1 balanced, 2 best).
    pub i_method_value: u32,
    /// `unsigned int nReserved[3]`.
    pub n_reserved: [u32; 3],
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::mem::{align_of, size_of};

    // Every expected number below is arithmetic over `CameraParams.h`, written out so a
    // reviewer can check it against the header rather than against the compiler.

    #[test]
    fn the_gige_device_info_is_the_size_the_header_gives_it() {
        // 5 u32 + (32+32+32+48+16+16) chars + 5 u32 = 20 + 176 + 20
        assert_eq!(size_of::<MvGigeDeviceInfo>(), 216);
        assert_eq!(align_of::<MvGigeDeviceInfo>(), 4);
    }

    #[test]
    fn the_usb3_device_info_is_the_size_the_header_gives_it() {
        // 4 u8 + 2 u16 + u32 + 8*64 chars + 2 u32 + 2 u32 = 4 + 4 + 4 + 512 + 8 + 8
        assert_eq!(size_of::<MvUsb3DeviceInfo>(), 540);
    }

    #[test]
    fn the_special_info_union_is_as_wide_as_the_headers_widest_arm() {
        // MV_GENTL_VIR_DEVICE_INFO: 9*64 + 7*4 = 576 + 28
        assert_eq!(size_of::<MvSpecialInfo>(), 604);
        assert!(size_of::<MvSpecialInfo>() >= size_of::<MvGigeDeviceInfo>());
        assert!(size_of::<MvSpecialInfo>() >= size_of::<MvUsb3DeviceInfo>());
    }

    #[test]
    fn the_device_info_header_fields_sit_before_the_union() {
        // 2+2+4+4+4+4+12 = 32, then the 604-byte union, align 4.
        assert_eq!(size_of::<MvCcDeviceInfo>(), 32 + 604);
        assert_eq!(align_of::<MvCcDeviceInfo>(), 4);
    }

    #[test]
    fn the_frame_info_is_exactly_the_256_bytes_the_header_lays_out() {
        // The one layout a wrong offset would corrupt a read through: p_buf_addr is
        // dereferenced for n_frame_len bytes.
        assert_eq!(size_of::<MvFrameOutInfoEx>(), 256);
        assert_eq!(align_of::<MvFrameOutInfoEx>(), 8);
    }

    #[test]
    fn the_frame_out_is_a_pointer_the_info_block_and_sixteen_reserved_words() {
        assert_eq!(size_of::<MvFrameOut>(), 8 + 256 + 64);
        assert_eq!(align_of::<MvFrameOut>(), 8);
    }

    #[test]
    fn the_save_param_is_the_64_bytes_the_header_lays_out() {
        assert_eq!(size_of::<MvSaveImageParamEx3>(), 64);
        assert_eq!(align_of::<MvSaveImageParamEx3>(), 8);
    }

    #[test]
    fn the_older_save_param_is_the_same_size_despite_its_narrower_dimensions() {
        // u16 width + u16 height, then 4 bytes of padding before the 8-aligned pointer:
        // the same 64 bytes as EX3's two u32s. Checked because the two are swapped by
        // changing one declaration, and a size change would be the thing to catch.
        assert_eq!(size_of::<MvSaveImageParamEx>(), 64);
        assert_eq!(align_of::<MvSaveImageParamEx>(), 8);
        assert_eq!(size_of::<MvSaveImageParamEx>(), size_of::<MvSaveImageParamEx3>());
    }

    #[test]
    fn an_empty_device_list_is_empty_rather_than_uninitialised() {
        let list = MvCcDeviceInfoList::default();
        assert_eq!(list.n_device_num, 0);
        assert!(list.p_device_info.iter().all(|p| p.is_null()));
    }

    #[test]
    fn a_default_frame_carries_no_buffer_so_a_failed_grab_cannot_be_read() {
        let frame = MvFrameOut::default();
        assert!(frame.p_buf_addr.is_null());
        assert_eq!(frame.st_frame_info.n_frame_len, 0);
    }
}
