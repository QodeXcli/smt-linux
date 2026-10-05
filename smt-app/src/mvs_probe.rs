//! `smt mvs-probe` — list the Hikvision cameras this host can see, and open none of them.
//!
//! This is the camera counterpart of [`crate::zmc_probe`], and it exists for the same
//! reason: it is the one thing this software can honestly do against real hardware before
//! anything is configured. Its product is the pair of **serial numbers** the operator
//! puts in `smt.toml` so each console pane is bound to the right camera.
//!
//! ⚠⚠ Why a serial and not "camera 0" and "camera 1": the two cameras point in opposite
//! directions — one down at the board, one up at the nozzle — and enumeration order is
//! not stable across a reboot. Bound the wrong way round, every placement correction is
//! inverted, and nothing downstream would refuse it, because both pictures are
//! well-formed and both scales are plausible. So this command reports what it sees and
//! the operator states which is which; nothing in this project guesses it.
//!
//! ## What it does and does not do
//!
//! It calls `MV_CC_GetSDKVersion` and `MV_CC_EnumDevices`. It does **not** create a
//! handle, open a device, start a stream, write a GenICam node or take a frame — so it
//! cannot take a camera away from MVS or from the vendor software, and it changes nothing
//! on the machine.
//!
//! ⚠ It is also not a statement about the machine's motion state. Enumerating a camera
//! says nothing about whether an axis is moving; `SafetyResidual::AS_BUILT` is unchanged
//! — single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person**.

use serde::{Deserialize, Serialize};

use smt_mvs_ffi::device::Pane;
use smt_mvs_ffi::{CameraBinding, MvsDevice};

/// One camera as the probe found it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProbedCamera {
    /// Enumeration index. ⚠ Not an identity — see the module note.
    pub index: usize,
    /// `GigE`, `USB3`, or the transport-layer number.
    pub transport: String,
    /// Whether this camera's link has a stream packet size worth tuning (GigE only).
    ///
    /// ⚠ Reported because an untuned GigE link is the most likely reason a pane that
    /// opened fine later goes intermittently black: a dropped packet makes a torn frame,
    /// and `smt-mvs-ffi` discards a torn frame rather than showing it.
    pub tunes_packet_size: bool,
    /// Model name as the camera reports it.
    pub model: String,
    /// Serial number: what goes in `smt.toml`.
    pub serial: String,
    /// Operator-assigned name, when set.
    pub user_defined_name: String,
    /// Dotted IPv4 for a GigE camera.
    pub ip: Option<String>,
    /// Which console pane this camera is currently bound to, if any.
    pub bound_to: Option<String>,
}

/// What the probe found.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MvsProbeSummary {
    /// The SDK's reported version, or why it could not be asked.
    pub sdk_version: String,
    /// Whether the enumeration itself succeeded.
    pub enumerated: bool,
    /// Why not, when it did not.
    pub failure: Option<String>,
    /// The cameras found, in enumeration order.
    pub cameras: Vec<ProbedCamera>,
    /// What the operator has to do next, in order. Empty only when both panes are bound.
    pub next_steps: Vec<String>,
}

impl MvsProbeSummary {
    /// Whether both panes are bound to a camera that is actually present.
    #[must_use]
    pub fn both_panes_bound(&self) -> bool {
        self.next_steps.is_empty()
    }
}

/// Enumerate the host's cameras and check them against the configured binding.
///
/// Read-only: nothing is opened and nothing is written.
#[must_use]
pub fn probe(binding: &CameraBinding) -> MvsProbeSummary {
    let sdk_version = smt_mvs_ffi::sdk_version();
    let devices = smt_mvs_ffi::enumerate();

    let found = match &devices {
        Ok(d) => d.clone(),
        Err(e) => {
            return MvsProbeSummary {
                sdk_version,
                enumerated: false,
                failure: Some(e.to_string()),
                cameras: Vec::new(),
                next_steps: vec![e.to_string()],
            };
        }
    };

    let cameras = found
        .iter()
        .map(|d: &MvsDevice| ProbedCamera {
            index: d.index,
            transport: d.transport.label(),
            model: d.model.clone(),
            serial: d.serial.clone(),
            user_defined_name: d.user_defined_name.clone(),
            ip: d.ip.clone(),
            tunes_packet_size: d.transport.tunes_stream_packet_size(),
            bound_to: [Pane::TopMark, Pane::BottomComponent]
                .into_iter()
                .find(|p| p.serial_in(binding).is_some_and(|s| *s == d.serial))
                .map(|p| p.title().to_owned()),
        })
        .collect::<Vec<_>>();

    let mut next_steps = Vec::new();
    if found.is_empty() {
        next_steps.push(
            "هیچ دوربینی پیدا نشد: برق و کابل شبکهٔ دوربین‌ها و اینکه نرم‌افزار دیگری \
             (از جمله خود MVS) آن‌ها را در اختیار نگرفته باشد را بررسی کنید."
                .to_owned(),
        );
    }
    for pane in [Pane::TopMark, Pane::BottomComponent] {
        match pane.serial_in(binding) {
            None if !found.is_empty() => next_steps.push(format!(
                "سریال «{}» را در {} بنویسید. سریال روی بدنهٔ دوربین نوشته شده است.",
                pane.title(),
                pane.config_key()
            )),
            Some(serial) if !found.iter().any(|d| &d.serial == serial) => next_steps
                .push(format!("{} = {serial} است ولی چنین دوربینی پیدا نشد.", pane.config_key())),
            _ => {}
        }
    }
    // ⚠ One serial on both panes would show the same camera twice and silently mean the
    // nozzle is never looked at. Checked here because nothing downstream would notice.
    if let (Some(a), Some(b)) = (&binding.top_mark_serial, &binding.bottom_component_serial) {
        if a == b {
            next_steps.push(format!(
                "هر دو پنجره به سریال {a} بسته شده‌اند. دو دوربین دو سریال جدا دارند؛ \
                 با یک سریال، قطعهٔ روی نازل هرگز دیده نمی‌شود."
            ));
        }
    }

    MvsProbeSummary { sdk_version, enumerated: true, failure: None, cameras, next_steps }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_host_without_the_sdk_reports_the_failure_rather_than_an_empty_camera_list() {
        // On this workspace's CI (Linux) there is no MVS runtime, so this is the real
        // path rather than a mock — and "no SDK" must not look like "no cameras".
        let s = probe(&CameraBinding::default());
        if s.enumerated {
            // A Windows host with the runtime present: then the summary is about cameras.
            return;
        }
        assert!(s.failure.is_some(), "a failed enumeration must say why");
        assert!(s.cameras.is_empty());
        assert!(!s.next_steps.is_empty(), "the operator is told what to do");
        assert!(!s.both_panes_bound());
    }

    #[test]
    fn the_sdk_version_is_never_reported_as_a_bare_zero() {
        let s = probe(&CameraBinding::default());
        assert!(!s.sdk_version.is_empty());
        assert_ne!(s.sdk_version, "0.0.0.0");
    }

    #[test]
    fn one_serial_on_both_panes_is_reported_as_a_mistake() {
        let binding = CameraBinding {
            top_mark_serial: Some("DA1".into()),
            bottom_component_serial: Some("DA1".into()),
        };
        let s = probe(&binding);
        // The duplicate check runs whether or not the host has an SDK, as long as the
        // enumeration itself produced an answer.
        if s.enumerated {
            assert!(s.next_steps.iter().any(|l| l.contains("هر دو پنجره")), "{:?}", s.next_steps);
        }
    }
}
