//! Camera acquisition, abstracted so the pipeline is testable without a camera.
//!
//! The machine has two cameras (`docs/legacy-system-report.md`): a downward **top mark**
//! camera that reads the PCB fiducials, and an upward **bottom component** camera that
//! sees how the picked part sits on the nozzle. The [`Camera`] trait is what the pipeline
//! drives; the real implementation binds the Hikvision MVS C SDK (see `crate::ffi`), and
//! a `MockCamera` (test-only) serves the tests.

use smt_contract::time::TimePoint;

/// Which camera.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CameraId {
    /// Downward camera reading PCB fiducial marks.
    TopMark,
    /// Upward camera reading the component held on the nozzle.
    BottomComponent,
}

/// A grabbed image frame. The pixels themselves are not owned here — the matcher works on
/// the camera's buffer — but the metadata the pipeline needs travels with it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHandle {
    /// Which camera produced it.
    pub camera: CameraId,
    /// Monotonic frame id from the acquisition, for the evidence record.
    pub frame_id: u64,
    /// Host monotonic time at which the trigger fired.
    pub triggered_at: TimePoint,
    /// Host monotonic time at which the buffer was ready.
    pub ready_at: TimePoint,
    /// Image dimensions in pixels.
    pub width_px: u32,
    /// Image height in pixels.
    pub height_px: u32,
}

impl FrameHandle {
    /// Trigger-to-ready latency.
    #[must_use]
    pub fn acquisition_latency(&self) -> smt_contract::time::DurationNs {
        self.ready_at.duration_since(self.triggered_at)
    }
}

/// Why a grab failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CameraError {
    /// No frame arrived within the trigger-to-result deadline.
    Timeout,
    /// The camera is not connected or not streaming.
    NotReady,
    /// The SDK returned an error, described.
    Sdk(String),
}

/// A triggerable camera.
pub trait Camera {
    /// Which camera this is.
    fn id(&self) -> CameraId;

    /// Trigger a grab and return the frame once its buffer is ready, or a
    /// [`CameraError`]. `now` is the host monotonic time of the trigger; the
    /// implementation stamps `triggered_at` from it so timing is measured against one
    /// clock.
    ///
    /// # Errors
    /// [`CameraError`] on timeout or an SDK failure.
    fn trigger_and_grab(&mut self, now: TimePoint) -> Result<FrameHandle, CameraError>;
}

#[cfg(test)]
pub use mock::MockCamera;

#[cfg(test)]
mod mock {
    use super::{Camera, CameraError, CameraId, FrameHandle};
    use smt_contract::time::{DurationNs, TimePoint};

    /// A scripted camera: each trigger returns the next queued outcome.
    #[derive(Debug)]
    pub struct MockCamera {
        id: CameraId,
        latency: DurationNs,
        next_frame_id: u64,
        /// If set, every grab fails with this error.
        pub fail_with: Option<CameraError>,
        /// Reported frame width.
        pub width_px: u32,
        /// Reported frame height.
        pub height_px: u32,
    }

    impl MockCamera {
        /// A mock that grabs successfully with the given acquisition latency.
        #[must_use]
        pub fn new(id: CameraId, latency: DurationNs) -> Self {
            MockCamera {
                id,
                latency,
                next_frame_id: 1,
                fail_with: None,
                width_px: 2448,
                height_px: 2048,
            }
        }
    }

    impl Camera for MockCamera {
        fn id(&self) -> CameraId {
            self.id
        }
        fn trigger_and_grab(&mut self, now: TimePoint) -> Result<FrameHandle, CameraError> {
            if let Some(err) = &self.fail_with {
                return Err(err.clone());
            }
            let frame_id = self.next_frame_id;
            self.next_frame_id += 1;
            Ok(FrameHandle {
                camera: self.id,
                frame_id,
                triggered_at: now,
                ready_at: now + self.latency,
                width_px: self.width_px,
                height_px: self.height_px,
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::time::DurationNs;

    #[test]
    fn a_grab_reports_its_acquisition_latency() {
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(12));
        let frame = cam.trigger_and_grab(TimePoint::from_nanos(0)).expect("grabs");
        assert_eq!(frame.acquisition_latency(), DurationNs::from_millis(12));
        assert_eq!(frame.camera, CameraId::TopMark);
        assert_eq!(frame.frame_id, 1);
    }

    #[test]
    fn a_camera_timeout_surfaces_as_an_error() {
        let mut cam = MockCamera::new(CameraId::TopMark, DurationNs::from_millis(12));
        cam.fail_with = Some(CameraError::Timeout);
        assert_eq!(cam.trigger_and_grab(TimePoint::START), Err(CameraError::Timeout));
    }
}
