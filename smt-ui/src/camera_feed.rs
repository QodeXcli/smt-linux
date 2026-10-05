//! The camera panes' source of frames.
//!
//! ## ⚠ Why the live view is not wired yet, stated where the code is
//!
//! `smt_vision::camera::Camera` is a trigger-and-grab trait returning a
//! `smt_vision::FrameHandle` — metadata, deliberately without pixels, because the
//! matcher works on the SDK's own buffer. A live view needs the pixels, and the real
//! camera backend does not exist: `smt-vision/src/ffi.rs` is behind a feature that
//! `compile_error!`s, because the Hikvision MVS headers (`MvCameraControl.h` and the
//! structures it defines) are not in this workspace. `CLAUDE.md` requires the **native**
//! MVS C SDK, not the `.NET` wrapper.
//!
//! That is the same shape as the motion blocker was, and it closed the same way: a header
//! arrived. ✓ **It has now closed here too** — `smt_mvs_ffi::MvsSource` implements
//! [`FrameSource`] over the real `MvCameraControl`, and nothing in this crate changed to
//! accommodate it: `/api/stream/{id}` and the MJPEG writer were already in place. What
//! remains in this module is [`NoCamera`], the stand-in a pane falls back to when there
//! is no MVS runtime, no camera enumerates, or nobody has said which camera is which.
//!
//! ⚠ A pane that is not live renders as a **panel of text saying why**, not as a blank
//! image or a frozen last frame. An operator who cannot tell "no camera" from "a camera
//! showing a dark field" has been told something false.

use serde::{Deserialize, Serialize};

/// Whether a pane can show anything.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum CameraStatus {
    /// Frames are arriving.
    Live {
        /// Frame width in pixels.
        width: u32,
        /// Frame height in pixels.
        height: u32,
    },
    /// Nothing to show, and why.
    Unavailable {
        /// The reason, in operator language.
        reason: String,
    },
}

/// A source of JPEG frames for one pane.
pub trait FrameSource: Send + Sync {
    /// The pane's stable id, used in its stream URL.
    fn id(&self) -> &str;

    /// What the operator calls it.
    fn title(&self) -> &str;

    /// What this camera is for.
    fn why(&self) -> &str;

    /// Whether it can show anything.
    fn status(&self) -> CameraStatus;

    /// The next JPEG frame. `None` ends the stream.
    ///
    /// An implementation that is not live returns `None` immediately; the front end does
    /// not open a stream for such a pane, and renders [`CameraStatus::Unavailable`]'s
    /// reason instead.
    fn next_jpeg(&self) -> Option<Vec<u8>> {
        None
    }
}

/// The pane for a camera this build cannot reach.
#[derive(Debug, Clone)]
pub struct NoCamera {
    id: String,
    title: String,
    why: String,
    reason: String,
}

impl NoCamera {
    /// A pane that explains itself.
    #[must_use]
    pub fn new(
        id: impl Into<String>,
        title: impl Into<String>,
        why: impl Into<String>,
        reason: impl Into<String>,
    ) -> Self {
        NoCamera { id: id.into(), title: title.into(), why: why.into(), reason: reason.into() }
    }

    /// What is missing before either camera can show a picture, in one sentence the
    /// operator can act on.
    ///
    /// ⚠ Narrowed 2026-10-05, after the owner supplied `libMvCameraControl.so.4.8.2.1`:
    /// the native library's 308 exports confirm every entry point this project needs and
    /// carry **no type information** — none mangled, and the file is stripped. What is
    /// missing is specifically `CameraParams.h`, which holds the `MV_FRAME_OUT` and
    /// `MV_CC_DEVICE_INFO_LIST` layouts, plus the Windows x64 library. See
    /// `docs/hikvision-sdk-findings.md`.
    pub const MISSING_SDK: &'static str = "SDK هایک‌ویژن در این نسخه وصل نشده است: \
        برای تصویر زنده به MvCameraControl.h و کتابخانه ۶۴ بیتی آن نیاز است.";

    /// The machine's two cameras, as `docs/legacy-system-report.md` describes them.
    #[must_use]
    pub fn as_built() -> Vec<Box<dyn FrameSource>> {
        vec![
            Box::new(NoCamera::new(
                "top-mark",
                "دوربین بالا (مارک برد)",
                "به پایین نگاه می‌کند و نشانه‌های (فیدوشال) روی برد را می‌خواند تا جای واقعی برد معلوم شود.",
                Self::MISSING_SDK,
            )),
            Box::new(NoCamera::new(
                "bottom-component",
                "دوربین پایین (قطعه روی نازل)",
                "به بالا نگاه می‌کند و می‌بیند قطعه چطور روی نازل نشسته، تا زاویه و جابه‌جایی‌اش اصلاح شود.",
                Self::MISSING_SDK,
            )),
        ]
    }
}

impl FrameSource for NoCamera {
    fn id(&self) -> &str {
        &self.id
    }
    fn title(&self) -> &str {
        &self.title
    }
    fn why(&self) -> &str {
        &self.why
    }
    fn status(&self) -> CameraStatus {
        CameraStatus::Unavailable { reason: self.reason.clone() }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_machine_has_two_panes_and_both_explain_themselves() {
        let panes = NoCamera::as_built();
        assert_eq!(panes.len(), 2);
        for p in &panes {
            assert!(!p.why().is_empty(), "every pane says what its camera is for");
            match p.status() {
                CameraStatus::Unavailable { reason } => {
                    assert!(reason.contains("MvCameraControl.h"), "{reason}");
                }
                CameraStatus::Live { .. } => panic!("no camera is wired in this build"),
            }
        }
    }

    #[test]
    fn a_pane_that_is_not_live_yields_no_frames_rather_than_a_blank_one() {
        let pane = NoCamera::new("x", "t", "w", "r");
        assert!(pane.next_jpeg().is_none());
    }
}
