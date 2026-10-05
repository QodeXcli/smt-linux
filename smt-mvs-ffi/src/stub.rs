//! The stand-in on every host that is not 64-bit Windows.
//!
//! `MvCameraControl` is a Windows DLL, so on Linux — where this workspace's CI runs —
//! there is nothing to link against. Same answer as `smt_zmc_ffi::stub`: the API exists
//! everywhere, so `smt-app` needs no `cfg` at its call sites and the Linux build keeps
//! type-checking the live path, and it refuses in words an operator can act on.
//!
//! ✓ The console itself is unaffected: it runs on every platform and reports each camera
//! pane as unavailable with the reason below.

use smt_ui::camera_feed::{FrameSource, NoCamera};

use crate::device::{CameraBinding, MvsDevice, Pane};
use crate::error::MvsError;

/// What a host would have to be.
pub const NEEDED: &str = "a 64-bit Windows host with the Hikvision MVS runtime installed";

/// Always refuses on this platform.
///
/// # Errors
/// Always [`MvsError::NotSupportedOnThisPlatform`].
pub fn enumerate() -> Result<Vec<MvsDevice>, MvsError> {
    Err(MvsError::NotSupportedOnThisPlatform { needed: NEEDED })
}

/// The SDK version — unavailable, said so rather than faked.
#[must_use]
pub fn sdk_version() -> String {
    format!("MvCameraControl not available on this host (needs {NEEDED})")
}

/// The console's two panes, both explaining that this host has no MVS runtime.
#[must_use]
pub fn panes(_binding: &CameraBinding) -> Vec<Box<dyn FrameSource>> {
    let reason = format!(
        "SDK هایک‌ویژن روی این سیستم نیست ({NEEDED}). \
         کنسول کار می‌کند؛ فقط تصویر زنده نیست."
    );
    [Pane::TopMark, Pane::BottomComponent]
        .into_iter()
        .map(|pane| {
            Box::new(NoCamera::new(pane.id(), pane.title(), pane.why(), reason.clone()))
                as Box<dyn FrameSource>
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_ui::camera_feed::CameraStatus;

    #[test]
    fn enumerating_from_a_non_windows_host_refuses_and_names_what_is_missing() {
        let err = enumerate().expect_err("no MVS library here");
        let shown = err.to_string();
        assert!(shown.contains("64-bit Windows"), "{shown}");
        assert!(shown.contains("console still runs"), "{shown}");
    }

    #[test]
    fn the_console_still_gets_two_panes_and_neither_claims_to_be_live() {
        let panes = panes(&CameraBinding::default());
        assert_eq!(panes.len(), 2, "a console with one pane reads as a one-camera machine");
        for p in &panes {
            assert!(!p.why().is_empty());
            assert!(p.next_jpeg().is_none(), "a pane that is not live yields no frames");
            match p.status() {
                CameraStatus::Unavailable { reason } => {
                    assert!(reason.contains("Windows"), "{reason}");
                }
                CameraStatus::Live { .. } => panic!("no camera is reachable from this host"),
            }
        }
    }

    #[test]
    fn the_sdk_version_is_reported_as_unavailable_rather_than_invented() {
        let v = sdk_version();
        assert!(v.contains("not available"), "{v}");
        assert!(!v.starts_with(char::is_numeric), "a fake version number: {v}");
    }
}
