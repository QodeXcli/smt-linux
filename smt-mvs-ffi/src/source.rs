//! The bridge from a real camera to the console's pane: `smt_ui::FrameSource`.
//!
//! `smt-ui` was written with this seam already in place — `camera_feed.rs` says *"When
//! the MVS headers arrive, a `MvsSource` implements `FrameSource` and nothing above it
//! changes"* — so this module is that implementation and the MJPEG route, the HTTP
//! server and the front end are untouched.
//!
//! ## ⚠ A pane that stops working says so, rather than freezing
//!
//! `smt_ui::camera_feed` states the rule: *a pane that is not live renders as a panel of
//! text saying why, not as a blank image or a frozen last frame.* That rule is kept here
//! through a failure too. When a grab fails, the reason is recorded and
//! [`MvsSource::status`] starts reporting [`CameraStatus::Unavailable`] with it, so the
//! operator sees *why* the picture stopped instead of looking at the last good frame and
//! believing it is current. A later successful grab clears it.
//!
//! ## ⚠⚠ Safety
//!
//! `SafetyResidual::AS_BUILT` is unchanged: single-channel safety wiring, no external
//! device monitoring, no guard interlock, and **the E-stop needs a person**. A picture
//! grants no authority — `smt_vision::pipeline::align` still refuses to call a correction
//! authoritative while the per-camera scale is unvalidated, which it is on this machine.

use std::sync::Mutex;

use smt_ui::camera_feed::{CameraStatus, FrameSource};

use crate::camera::MvsCamera;
use crate::device::{plan_pane, CameraBinding, MvsDevice, Pane, PanePlan};
use crate::error::MvsError;

/// How long a grab waits for the next frame. Longer than any sane frame interval and
/// short enough that a dead camera is reported rather than hanging the stream thread.
pub const GRAB_TIMEOUT_MS: u32 = 1000;

/// What the pane currently knows about its own picture.
#[derive(Debug, Default)]
struct PaneState {
    width: u32,
    height: u32,
    /// `Some` means the pane is not live, and this is why.
    fault: Option<String>,
}

/// A console pane backed by a real Hikvision camera.
#[derive(Debug)]
pub struct MvsSource {
    pane: Pane,
    camera: Mutex<MvsCamera>,
    state: Mutex<PaneState>,
    /// Set when this is a GigE camera whose stream packet size could not be tuned.
    packet_note: Option<String>,
}

impl MvsSource {
    /// Open the camera with this serial and bind it to this pane.
    ///
    /// One frame is grabbed here, which is what establishes the pane's dimensions and
    /// proves the stream actually produces pictures — an open that succeeds and a stream
    /// that never yields are different failures, and the operator should learn about the
    /// second one at startup rather than from an empty pane.
    ///
    /// # Errors
    /// [`MvsError`] from the open or from that first grab.
    pub fn open(pane: Pane, serial: &str) -> Result<Self, MvsError> {
        let mut camera = MvsCamera::open_by_serial(serial)?;
        let (_first, width, height) = camera.grab_jpeg(GRAB_TIMEOUT_MS)?;
        // ⚠ A GigE camera that could not be tuned still streams, so this is not a failure
        // — but it is the most likely cause of a pane that later goes intermittently
        // black, so it is kept where `status_note` can report it rather than discarded.
        let packet_note = camera.packet_size_note().map(str::to_owned);
        Ok(MvsSource {
            pane,
            camera: Mutex::new(camera),
            state: Mutex::new(PaneState { width, height, fault: None }),
            packet_note,
        })
    }

    /// Which camera this pane ended up bound to.
    #[must_use]
    pub fn device(&self) -> Option<MvsDevice> {
        self.camera.lock().ok().map(|c| c.device().clone())
    }

    /// The stream packet size applied to this camera's link, if any. GigE only.
    #[must_use]
    pub fn packet_size(&self) -> Option<i64> {
        self.camera.lock().ok().and_then(|c| c.packet_size())
    }

    /// A caveat about this pane that is not a failure: today, only an untuned GigE link.
    ///
    /// ⚠ Kept separate from [`CameraStatus::Unavailable`] on purpose. The pane *is* live;
    /// the note says what would explain it going intermittently black later. Folding the
    /// two together would either hide a working camera or cry wolf about one.
    #[must_use]
    pub fn caveat(&self) -> Option<&str> {
        self.packet_note.as_deref()
    }
}

impl FrameSource for MvsSource {
    fn id(&self) -> &str {
        self.pane.id()
    }

    fn title(&self) -> &str {
        self.pane.title()
    }

    fn why(&self) -> &str {
        self.pane.why()
    }

    fn status(&self) -> CameraStatus {
        let Ok(state) = self.state.lock() else {
            // A poisoned lock means a grab panicked. Reporting Live here would show a
            // frozen pane as current.
            return CameraStatus::Unavailable {
                reason: "وضعیت این دوربین نامعلوم است: خطای داخلی در نخِ تصویر.".to_owned(),
            };
        };
        match &state.fault {
            Some(reason) => CameraStatus::Unavailable { reason: reason.clone() },
            None => CameraStatus::Live { width: state.width, height: state.height },
        }
    }

    fn next_jpeg(&self) -> Option<Vec<u8>> {
        let mut camera = self.camera.lock().ok()?;
        match camera.grab_jpeg(GRAB_TIMEOUT_MS) {
            Ok((jpeg, width, height)) => {
                if let Ok(mut state) = self.state.lock() {
                    state.width = width;
                    state.height = height;
                    state.fault = None;
                }
                Some(jpeg)
            }
            Err(e) => {
                // ⚠ Recorded, so `status` stops claiming the pane is live. Returning
                // None ends this MJPEG response; the front end reopens the stream and
                // then reads the reason from the state endpoint.
                if let Ok(mut state) = self.state.lock() {
                    state.fault = Some(format!("تصویر قطع شد: {e}"));
                }
                None
            }
        }
    }
}

/// Build the console's two camera panes: live where the binding and the hardware allow
/// it, and an explaining panel everywhere else.
///
/// Never returns fewer than two panes. A console with a missing pane would read as a
/// machine with one camera.
#[must_use]
pub fn panes(binding: &CameraBinding) -> Vec<Box<dyn FrameSource>> {
    let devices = crate::camera::enumerate();
    [Pane::TopMark, Pane::BottomComponent]
        .into_iter()
        .map(|pane| match plan_pane(pane, binding, &devices) {
            PanePlan::Open { serial } => match MvsSource::open(pane, &serial) {
                Ok(src) => Box::new(src) as Box<dyn FrameSource>,
                Err(e) => Box::new(smt_ui::camera_feed::NoCamera::new(
                    pane.id(),
                    pane.title(),
                    pane.why(),
                    format!("دوربین {serial} باز نشد: {e}"),
                )) as Box<dyn FrameSource>,
            },
            PanePlan::Explain { reason } => Box::new(smt_ui::camera_feed::NoCamera::new(
                pane.id(),
                pane.title(),
                pane.why(),
                reason,
            )) as Box<dyn FrameSource>,
        })
        .collect()
}
