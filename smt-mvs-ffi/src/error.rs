//! What an MVS return code means, and what a failure means for the machine.
//!
//! Every code below is transcribed from `MvErrorDefine.h` with its own value. The table
//! is not exhaustive — the header defines about ninety across five ranges — and that is
//! the point of [`describe_code`]: a code it does not know is reported **with its number
//! and its range**, never folded into a generic failure and never reported as success.

use core::fmt;

/// `#define MV_OK 0x00000000` — `MvErrorDefine.h` line 14.
pub const MV_OK: i32 = 0;

/// Describe an MVS return code in operator language.
///
/// ⚠ An unknown code is described as unknown, with its hexadecimal value and which
/// range of the header it falls in. The alternative — a catch-all "camera error" — would
/// make the one case where the picture is wrong indistinguishable from the twenty where
/// it is merely absent.
#[must_use]
pub fn describe_code(code: i32) -> String {
    // The header writes these as unsigned hex; a C `int` return carries them back with
    // the top bit set, so compare as u32 rather than sign-extending by accident.
    let c = code as u32;
    let known = match c {
        0x0000_0000 => "MV_OK: success",
        0x8000_0000 => "MV_E_HANDLE: invalid or already-destroyed handle",
        0x8000_0001 => "MV_E_SUPPORT: this camera does not support the call",
        0x8000_0002 => "MV_E_BUFOVER: the SDK's own buffer overflowed",
        0x8000_0003 => "MV_E_CALLORDER: the calls were made in the wrong order",
        0x8000_0004 => "MV_E_PARAMETER: a parameter is wrong",
        0x8000_0006 => "MV_E_RESOURCE: the SDK could not get a resource it needed",
        0x8000_0007 => "MV_E_NODATA: no frame arrived within the timeout",
        0x8000_0008 => "MV_E_PRECONDITION: the camera is not in a state that allows this",
        0x8000_0009 => "MV_E_VERSION: SDK and camera versions do not match",
        0x8000_000A => "MV_E_NOENOUGH_BUF: the buffer passed in is too small",
        0x8000_000B => "MV_E_ABNORMAL_IMAGE: the frame is damaged — packets lost or incomplete",
        0x8000_000C => "MV_E_LOAD_LIBRARY: a library the SDK needs could not be loaded",
        0x8000_0010 => "MV_E_BUF_IN_USE: that buffer is still in use — it was not freed",
        0x8000_0011 => "MV_E_BUF_INVALID: the buffer is not valid",
        0x8000_0013 => "MV_E_NOENOUGH_BUF_NUM: too many frames held without freeing",
        0x8000_0014 => "MV_E_PORT_IN_USE: the port is taken by another application",
        0x8000_0015 => "MV_E_IMAGE_DECODEC: the image could not be encoded or decoded",
        0x8000_001A => "MV_E_NORESPONSE: the camera did not answer",
        0x8000_0020 => "MV_E_DEV_OFFLINE: the camera is offline — cable, power or network",
        0x8000_0021 => "MV_E_DEV_SUPPORT: the camera does not support this",
        0x8000_0022 => "MV_E_PLATFORM_SUPPORT: this platform does not support this",
        0x8000_0025 => "MV_E_PARAMETER_RANGE: the value is out of the node's range",
        0x8000_0027 => "MV_E_IMAGE_INFO_INVALID: the frame's own description is not valid",
        0x8000_0028 => "MV_E_RESOURCE_IN_USE: the resource is in use",
        0x8000_0046 => "MV_E_DEV_ACCESS_DENIED: another application holds the camera",
        0x8000_0047 => "MV_E_DEV_BUSY: the camera is busy",
        0x8000_0048 => "MV_E_DEV_MSG_TIMEOUT: the camera did not answer in time",
        0x8000_00FE => "MV_E_INTERNAL: an internal SDK error",
        0x8000_00FF => "MV_E_UNKNOW: the SDK itself does not know what went wrong",
        _ => "",
    };
    if !known.is_empty() {
        return known.to_owned();
    }
    // Not in the table. Say so, and say where the header puts it — the range is the
    // actionable part: a GigE code means the network, a GenICam code means the node.
    let range = match c {
        0x8000_0100..=0x8000_01FF => "a GenICam error (a feature node, not the camera)",
        0x8000_0200..=0x8000_02FF => "a GigE error (the network link to the camera)",
        0x8000_0300..=0x8000_03FF => "a USB error (the USB link to the camera)",
        0x8000_0000..=0x8000_00FF => "a general SDK error",
        _ if c & 0x8000_0000 != 0 => "an error outside the ranges this project transcribed",
        _ => "not an error code the header defines as a failure",
    };
    format!("MVS code 0x{c:08X}: {range} — not in this project's table; see MvErrorDefine.h")
}

/// Why a camera could not be reached, opened or read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MvsError {
    /// There is no `MvCameraControl` to link against on this host.
    NotSupportedOnThisPlatform {
        /// What a host would have to be for this to work.
        needed: &'static str,
    },
    /// An SDK call failed. The call is named so a reader knows how far it got.
    SdkCall {
        /// Which entry point.
        call: &'static str,
        /// Its return code.
        code: i32,
        /// What that code means.
        meaning: String,
    },
    /// No camera was found at all.
    NoCameraFound,
    /// A camera was asked for by serial number and that serial is not present.
    SerialNotFound {
        /// The serial that was asked for.
        wanted: String,
        /// The serials that were actually present.
        found: Vec<String>,
    },
    /// A string bound for the SDK contains an interior NUL and cannot be a C string.
    NotCString {
        /// Which argument.
        what: &'static str,
    },
    /// The frame arrived and is larger than the SDK's encoder can express.
    ///
    /// ⚠ A refusal, not a resize. `MV_CC_SaveImageEx2` takes `unsigned short` dimensions
    /// and caps JPEG at 65 500 px per side; narrowing a larger width would wrap, and the
    /// SDK would return a **correctly encoded picture of the wrong thing** — which no
    /// check downstream could tell from a good frame.
    FrameTooLargeToEncode {
        /// The frame's width in pixels.
        width: u32,
        /// Its height in pixels.
        height: u32,
        /// The encoder's largest side.
        limit: u32,
    },
    /// The frame arrived, and it is not whole.
    ///
    /// ⚠ Kept distinct from an absent frame on purpose. `smt_ui::CameraStatus` already
    /// separates "cannot see" from "sees nothing"; this is the third case — *saw
    /// something, and part of it is missing* — and a torn frame shown as if whole is how
    /// a fiducial gets read in the wrong place.
    FrameIncomplete {
        /// How many packets the SDK reported lost.
        lost_packets: u32,
    },
}

impl fmt::Display for MvsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            MvsError::NotSupportedOnThisPlatform { needed } => write!(
                f,
                "no Hikvision MVS library on this host (needs {needed}); \
                 the console still runs and reports the camera panes as unavailable"
            ),
            MvsError::SdkCall { call, code, meaning } => {
                write!(f, "{call} failed (0x{:08X}): {meaning}", *code as u32)
            }
            MvsError::NoCameraFound => write!(
                f,
                "no Hikvision camera enumerated: check power, the cable, and that no other \
                 application (MVS itself included) holds the camera"
            ),
            MvsError::SerialNotFound { wanted, found } => {
                if found.is_empty() {
                    write!(f, "camera with serial {wanted} not found; no camera was enumerated")
                } else {
                    write!(
                        f,
                        "camera with serial {wanted} not found; enumerated: {}",
                        found.join(", ")
                    )
                }
            }
            MvsError::NotCString { what } => {
                write!(f, "{what} contains an interior NUL and cannot be passed to the SDK")
            }
            MvsError::FrameTooLargeToEncode { width, height, limit } => write!(
                f,
                "the frame is {width}x{height} px and this SDK's JPEG encoder handles at most \
                 {limit} px per side. It is refused rather than resized: a narrowed width \
                 would encode cleanly and show the wrong thing"
            ),
            MvsError::FrameIncomplete { lost_packets } => write!(
                f,
                "the frame is incomplete: {lost_packets} packet(s) lost. \
                 It is discarded rather than shown, because a torn frame read as whole \
                 puts a fiducial in the wrong place"
            ),
        }
    }
}

impl std::error::Error for MvsError {}

impl MvsError {
    /// Build an [`MvsError::SdkCall`] from a non-`MV_OK` return.
    #[must_use]
    pub fn from_code(call: &'static str, code: i32) -> Self {
        MvsError::SdkCall { call, code, meaning: describe_code(code) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_codes_an_operator_will_actually_see_are_described_in_words() {
        assert!(describe_code(0x8000_0020_u32 as i32).contains("offline"));
        assert!(describe_code(0x8000_0007_u32 as i32).contains("no frame"));
        assert!(describe_code(0x8000_0046_u32 as i32).contains("another application"));
    }

    #[test]
    fn an_unknown_code_is_reported_as_unknown_with_its_number_and_its_range() {
        // Deliberately a code the table does not carry, inside the GigE range.
        let shown = describe_code(0x8000_02AB_u32 as i32);
        assert!(shown.contains("0x800002AB"), "{shown}");
        assert!(shown.contains("GigE"), "{shown}");
        assert!(shown.contains("not in this project's table"), "{shown}");
    }

    #[test]
    fn an_unknown_code_is_never_described_as_success() {
        for code in [0x8000_00AA_u32, 0x8000_01AB, 0x8000_03CD, 0x1234_5678] {
            let shown = describe_code(code as i32);
            assert!(!shown.contains("success"), "0x{code:08X} described as success: {shown}");
        }
    }

    #[test]
    fn a_torn_frame_and_an_absent_frame_are_different_errors() {
        let torn = MvsError::FrameIncomplete { lost_packets: 3 };
        let absent = MvsError::from_code("MV_CC_GetImageBuffer", 0x8000_0007_u32 as i32);
        assert_ne!(torn, absent);
        assert!(torn.to_string().contains("discarded"), "{torn}");
        assert!(torn.to_string().contains("wrong place"), "a torn frame says why: {torn}");
    }

    #[test]
    fn a_missing_serial_lists_what_was_actually_there() {
        let e = MvsError::SerialNotFound {
            wanted: "DA1234567".into(),
            found: vec!["DA7654321".into()],
        };
        let shown = e.to_string();
        assert!(shown.contains("DA1234567") && shown.contains("DA7654321"), "{shown}");
    }

    #[test]
    fn an_oversized_frame_is_refused_and_says_it_was_not_resized() {
        let e = MvsError::FrameTooLargeToEncode { width: 70_000, height: 2048, limit: 65_500 };
        let shown = e.to_string();
        assert!(shown.contains("70000") && shown.contains("65500"), "{shown}");
        assert!(shown.contains("refused rather than resized"), "{shown}");
        // Distinct from a torn frame: different cause, different thing to do about it.
        assert_ne!(e, MvsError::FrameIncomplete { lost_packets: 1 });
    }

    #[test]
    fn a_platform_without_the_library_says_the_console_still_runs() {
        let e = MvsError::NotSupportedOnThisPlatform { needed: "64-bit Windows with MVS" };
        assert!(e.to_string().contains("console still runs"), "{e}");
    }
}
