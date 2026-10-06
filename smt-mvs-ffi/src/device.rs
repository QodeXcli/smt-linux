//! What an enumerated camera is, and how a pane is bound to one.
//!
//! Platform-independent on purpose: the decision *which camera is the top-mark camera*
//! is the part of this binding that can be wrong in a way no gate downstream catches, so
//! it is written where CI can test it rather than behind a Windows `cfg`.

use crate::error::MvsError;

/// How a camera is attached.
///
/// ⚠⚠ Typed rather than a string, because two code paths now branch on it and a typo in a
/// string comparison would fail *silently*: `MV_CC_GetOptimalPacketSize` is documented as
/// unsupported on USB3 and CameraLink (`MvCameraControl.h` 2173–2186), so calling it on the
/// wrong transport is an error swallowed at best, and **not** calling it on the GigE camera
/// leaves that camera on a default packet size — which shows up as lost packets, which this
/// crate correctly discards, which shows up as a camera pane that is simply black.
///
/// ⚠ The owner pointed out on 2026-10-05 that this machine's two cameras are **not the same
/// kind**: one GigE, one USB. So the mixed case is the real case here, not an edge case.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Transport {
    /// GigE Vision, over Ethernet. ⚠ Needs the host NIC on a reachable subnet, and benefits
    /// from a tuned stream packet size.
    Gige,
    /// USB3 Vision.
    Usb3,
    /// A transport-layer type this project did not transcribe, carried as its number.
    Other(u32),
}

impl Transport {
    /// What to print.
    #[must_use]
    pub fn label(self) -> String {
        match self {
            Transport::Gige => "GigE".to_owned(),
            Transport::Usb3 => "USB3".to_owned(),
            Transport::Other(n) => format!("transport layer 0x{n:08X}"),
        }
    }

    /// Whether `MV_CC_GetOptimalPacketSize` applies. GigE only, per the header.
    #[must_use]
    pub fn tunes_stream_packet_size(self) -> bool {
        matches!(self, Transport::Gige)
    }
}

/// One enumerated camera, copied out of the SDK's own storage.
///
/// ⚠ Copied rather than borrowed on purpose: `CameraParams.h` says the device list's
/// pointers are invalidated by the next enumeration, and a borrowed view of SDK memory
/// would be a lifetime the borrow checker could not police.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MvsDevice {
    /// Position in this enumeration.
    ///
    /// ⚠ Not stable across reboots. It is kept because `MV_CC_CreateHandle` needs the
    /// list slot, and it must never be what binds a pane to a camera.
    pub index: usize,
    /// How it is attached.
    pub transport: Transport,
    /// Model name as the camera reports it.
    pub model: String,
    /// Serial number. The only stable identity a pane may use.
    pub serial: String,
    /// Operator-assigned name, when the camera carries one.
    pub user_defined_name: String,
    /// Dotted IPv4, for a GigE camera.
    pub ip: Option<String>,
}

impl MvsDevice {
    /// One line an operator can read off the screen and compare with the label on the
    /// camera body.
    #[must_use]
    pub fn describe(&self) -> String {
        let mut s = format!("[{}] {} {}", self.index, self.transport.label(), self.model);
        if !self.serial.is_empty() {
            s.push_str(&format!(" serial {}", self.serial));
        }
        if let Some(ip) = &self.ip {
            s.push_str(&format!(" at {ip}"));
        }
        if !self.user_defined_name.is_empty() {
            s.push_str(&format!(" (\"{}\")", self.user_defined_name));
        }
        s
    }
}

/// Which physical cameras the two panes are bound to, by serial number.
///
/// ⚠⚠ There is no default and no fallback to enumeration order. This machine's two
/// cameras point in **opposite directions** — one down at the board, one up at the nozzle
/// — so binding them the wrong way round inverts every placement correction, and nothing
/// downstream would refuse it: both pictures are well-formed, both scales are plausible,
/// and the gantry would simply place parts in mirrored error. `CLAUDE.md`'s rule about
/// invented calibration applies to identity too, so an unconfigured pane says it is
/// unconfigured and lists the serials it can see.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CameraBinding {
    /// Serial of the downward camera that reads PCB fiducials.
    pub top_mark_serial: Option<String>,
    /// Serial of the upward camera that sees the part on the nozzle.
    pub bottom_component_serial: Option<String>,
}

/// Which pane.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pane {
    /// The downward camera, reading PCB fiducials.
    TopMark,
    /// The upward camera, reading the part on the nozzle.
    BottomComponent,
}

impl Pane {
    /// The stream id used in the pane's URL.
    #[must_use]
    pub fn id(self) -> &'static str {
        match self {
            Pane::TopMark => "top-mark",
            Pane::BottomComponent => "bottom-component",
        }
    }

    /// What the operator calls it.
    #[must_use]
    pub fn title(self) -> &'static str {
        match self {
            Pane::TopMark => "دوربین بالا (مارک برد)",
            Pane::BottomComponent => "دوربین پایین (قطعه روی نازل)",
        }
    }

    /// What this camera is for, in the operator's own terms.
    #[must_use]
    pub fn why(self) -> &'static str {
        match self {
            Pane::TopMark => {
                "به پایین نگاه می‌کند و نشانه‌های (فیدوشال) روی برد را می‌خواند تا جای واقعی برد معلوم شود."
            }
            Pane::BottomComponent => {
                "به بالا نگاه می‌کند و می‌بیند قطعه چطور روی نازل نشسته، تا زاویه و جابه‌جایی‌اش اصلاح شود."
            }
        }
    }

    /// The configured serial for this pane, if any.
    #[must_use]
    pub fn serial_in(self, binding: &CameraBinding) -> Option<&String> {
        match self {
            Pane::TopMark => binding.top_mark_serial.as_ref(),
            Pane::BottomComponent => binding.bottom_component_serial.as_ref(),
        }
    }

    /// The config key an operator sets to bind this pane.
    #[must_use]
    pub fn config_key(self) -> &'static str {
        match self {
            Pane::TopMark => "cameras.top_mark_serial",
            Pane::BottomComponent => "cameras.bottom_component_serial",
        }
    }
}

/// What a pane should do, decided from the enumeration and the binding alone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PanePlan {
    /// Open this camera and stream it.
    Open {
        /// Its serial number.
        serial: String,
    },
    /// Show text, and why.
    Explain {
        /// The reason, in operator language.
        reason: String,
    },
}

/// Decide what each pane does.
///
/// `devices` is the enumeration result — `Err` included, because a failed enumeration is
/// a reason to show the operator, not a reason to crash the console.
#[must_use]
pub fn plan_pane(
    pane: Pane,
    binding: &CameraBinding,
    devices: &Result<Vec<MvsDevice>, MvsError>,
) -> PanePlan {
    let devices = match devices {
        Ok(d) => d,
        Err(e) => {
            return PanePlan::Explain {
                reason: format!("دوربین‌ها شناسایی نشدند: {e}")
            };
        }
    };
    if devices.is_empty() {
        return PanePlan::Explain {
            reason: "هیچ دوربین هایک‌ویژنی پیدا نشد: برق، کابل شبکه و اینکه برنامه دیگری \
                     (از جمله خود MVS) دوربین را در اختیار نگرفته باشد را بررسی کنید."
                .to_owned(),
        };
    }
    let Some(serial) = pane.serial_in(binding) else {
        // ⚠ The refusal that matters. See `CameraBinding`.
        let seen: Vec<String> = devices.iter().map(MvsDevice::describe).collect();
        return PanePlan::Explain {
            reason: format!(
                "دوربین پیدا شد ولی مشخص نیست کدام است. سریال را در {} تنظیم کنید. \
                 دوربین‌های موجود: {}. \
                 ⚠ این تنظیم حدسی نمی‌شود: جابه‌جا بودن دو دوربین همهٔ اصلاح‌های جای قطعه را برعکس می‌کند.",
                pane.config_key(),
                seen.join(" | ")
            ),
        };
    };
    if !devices.iter().any(|d| &d.serial == serial) {
        let seen: Vec<String> = devices.iter().map(|d| d.serial.clone()).collect();
        return PanePlan::Explain {
            reason: format!(
                "دوربینی با سریال {serial} پیدا نشد. سریال‌های موجود: {}.",
                seen.join(", ")
            ),
        };
    }
    PanePlan::Open { serial: serial.clone() }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(index: usize, serial: &str) -> MvsDevice {
        MvsDevice {
            index,
            transport: Transport::Gige,
            model: "MV-CS016-10GC".into(),
            serial: serial.into(),
            user_defined_name: String::new(),
            ip: Some("192.168.3.64".into()),
        }
    }

    #[test]
    fn a_configured_serial_that_is_present_opens() {
        let binding = CameraBinding {
            top_mark_serial: Some("DA1".into()),
            bottom_component_serial: Some("DA2".into()),
        };
        let devices = Ok(vec![device(0, "DA1"), device(1, "DA2")]);
        assert_eq!(
            plan_pane(Pane::TopMark, &binding, &devices),
            PanePlan::Open { serial: "DA1".into() }
        );
        assert_eq!(
            plan_pane(Pane::BottomComponent, &binding, &devices),
            PanePlan::Open { serial: "DA2".into() }
        );
    }

    #[test]
    fn two_cameras_and_no_binding_refuses_to_guess_which_is_which() {
        // ⚠ The whole point: enumeration order must not decide this.
        let devices = Ok(vec![device(0, "DA1"), device(1, "DA2")]);
        for pane in [Pane::TopMark, Pane::BottomComponent] {
            match plan_pane(pane, &CameraBinding::default(), &devices) {
                PanePlan::Explain { reason } => {
                    assert!(reason.contains("DA1") && reason.contains("DA2"), "{reason}");
                    assert!(reason.contains(pane.config_key()), "{reason}");
                    assert!(
                        reason.contains("برعکس"),
                        "it must say why it will not guess: {reason}"
                    );
                }
                PanePlan::Open { serial } => {
                    panic!("{pane:?} opened {serial} with nothing configured")
                }
            }
        }
    }

    #[test]
    fn a_single_camera_is_still_not_assumed_to_be_either_pane() {
        // Even with exactly one camera, which direction it points is not derivable.
        let devices = Ok(vec![device(0, "DA1")]);
        assert!(matches!(
            plan_pane(Pane::TopMark, &CameraBinding::default(), &devices),
            PanePlan::Explain { .. }
        ));
    }

    #[test]
    fn a_configured_serial_that_is_absent_lists_what_was_there() {
        let binding = CameraBinding { top_mark_serial: Some("DA9".into()), ..Default::default() };
        let devices = Ok(vec![device(0, "DA1")]);
        match plan_pane(Pane::TopMark, &binding, &devices) {
            PanePlan::Explain { reason } => {
                assert!(reason.contains("DA9") && reason.contains("DA1"), "{reason}");
            }
            PanePlan::Open { .. } => panic!("opened a camera that is not present"),
        }
    }

    #[test]
    fn no_camera_at_all_says_what_to_check() {
        let devices = Ok(vec![]);
        match plan_pane(Pane::TopMark, &CameraBinding::default(), &devices) {
            PanePlan::Explain { reason } => assert!(reason.contains("MVS"), "{reason}"),
            PanePlan::Open { .. } => panic!("opened a camera with none enumerated"),
        }
    }

    #[test]
    fn a_failed_enumeration_becomes_a_reason_rather_than_a_panic() {
        let devices: Result<Vec<MvsDevice>, MvsError> =
            Err(MvsError::NotSupportedOnThisPlatform { needed: "64-bit Windows with MVS" });
        match plan_pane(Pane::BottomComponent, &CameraBinding::default(), &devices) {
            PanePlan::Explain { reason } => assert!(reason.contains("Windows"), "{reason}"),
            PanePlan::Open { .. } => panic!("opened a camera on a host with no SDK"),
        }
    }

    #[test]
    fn every_pane_names_itself_its_purpose_and_its_config_key() {
        for pane in [Pane::TopMark, Pane::BottomComponent] {
            assert!(!pane.id().is_empty());
            assert!(!pane.title().is_empty());
            assert!(!pane.why().is_empty());
            assert!(pane.config_key().starts_with("cameras."));
        }
        assert_ne!(Pane::TopMark.id(), Pane::BottomComponent.id());
    }

    #[test]
    fn only_a_gige_camera_has_a_stream_packet_size_to_tune() {
        // The header: MV_CC_GetOptimalPacketSize is unsupported on USB3 and CameraLink.
        assert!(Transport::Gige.tunes_stream_packet_size());
        assert!(!Transport::Usb3.tunes_stream_packet_size());
        assert!(!Transport::Other(0x40).tunes_stream_packet_size());
    }

    #[test]
    fn an_unrecognised_transport_prints_its_number_rather_than_a_guess() {
        assert_eq!(Transport::Other(0x40).label(), "transport layer 0x00000040");
        assert_eq!(Transport::Gige.label(), "GigE");
    }

    #[test]
    fn two_cameras_of_different_kinds_are_both_enumerable_and_still_not_auto_bound() {
        // ⚠ The owner's machine: one GigE, one USB. Different kinds make them easy for a
        // person to tell apart in the probe, and still say nothing about which way either
        // points — so the refusal to guess is unchanged by the mixture.
        let devices = Ok(vec![
            MvsDevice { transport: Transport::Gige, ..device(0, "DA1") },
            MvsDevice { transport: Transport::Usb3, ..device(1, "DA2") },
        ]);
        for pane in [Pane::TopMark, Pane::BottomComponent] {
            match plan_pane(pane, &CameraBinding::default(), &devices) {
                PanePlan::Explain { reason } => {
                    assert!(reason.contains("GigE") && reason.contains("USB3"), "{reason}");
                }
                PanePlan::Open { .. } => panic!("{pane:?} auto-bound on transport"),
            }
        }
    }

    #[test]
    fn a_device_description_carries_what_is_printed_on_the_camera() {
        let d = device(2, "DA42");
        let shown = d.describe();
        assert!(shown.contains("DA42") && shown.contains("MV-CS016-10GC"), "{shown}");
        assert!(shown.contains("192.168.3.64"), "{shown}");
    }
}
