//! Producing the contract's [`MotionProof`] from what the host commanded and what the
//! axes report back.
//!
//! **Feedback is per-axis and honest.** Historically this machine had *no* encoder
//! feedback to the controller (`docs/firmware-findings.md §5`): the firmware tracked
//! position by counting its own pulses, so every axis was open-loop and following-error
//! was not computable. That is the default here.
//!
//! A SIKO MS500/MSK500 linear scale is being added to close the loop. An axis is only
//! reported [`AxisFeedback::Closed`] once it is **configured** as such *and* its measured
//! position actually reaches the host — which requires firmware that reads the scale and
//! reports it (the current vendor firmware does not). For a closed-loop axis with both a
//! commanded setpoint and a measured position this cycle, `following_error = measured −
//! commanded`; otherwise it stays `None` — "cannot determine", never zero.

use crate::udp::Telemetry;
use smt_contract::physical_parameter::AxisId;
use smt_contract::runtime_contract::{AxisFeedback, AxisProof, MotionProof};
use std::collections::{BTreeMap, BTreeSet};

/// A per-axis soft workspace, in the axis's own unit (mm for X/Y/Z, degrees for R).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AxisWorkspace {
    /// Which axis this bounds.
    pub axis: AxisId,
    /// Inclusive lower bound.
    pub min: f64,
    /// Inclusive upper bound.
    pub max: f64,
}

impl AxisWorkspace {
    fn contains(&self, v: f64) -> bool {
        v >= self.min && v <= self.max
    }
}

/// Tracks commanded setpoints, measured positions, feedback configuration, firmware
/// acceptance, and quarantine, and produces a [`MotionProof`] each cycle. Holds no
/// socket — the receive loop feeds it — so it is fully host-testable.
#[derive(Debug, Clone, Default)]
pub struct MotionTracker {
    workspace: BTreeMap<AxisId, AxisWorkspace>,
    /// Per-axis feedback capability; absent means [`AxisFeedback::OpenLoop`].
    feedback: BTreeMap<AxisId, AxisFeedback>,
    commanded: BTreeMap<AxisId, f64>,
    measured: BTreeMap<AxisId, f64>,
    rejected: BTreeSet<AxisId>,
    quarantined: BTreeSet<AxisId>,
    last_xy: Option<Telemetry>,
}

impl MotionTracker {
    /// A tracker with the given per-axis workspaces, every axis open-loop. Mark axes
    /// closed-loop with [`MotionTracker::set_feedback`] as their scales come online.
    #[must_use]
    pub fn new(workspaces: impl IntoIterator<Item = AxisWorkspace>) -> Self {
        Self {
            workspace: workspaces.into_iter().map(|w| (w.axis, w)).collect(),
            ..Self::default()
        }
    }

    /// Configure an axis's feedback capability. Set [`AxisFeedback::Closed`] only for an
    /// axis whose measured position genuinely reaches the host (a wired SIKO scale read
    /// by firmware that reports it) — otherwise a `Closed` claim overstates the hardware.
    pub fn set_feedback(&mut self, axis: AxisId, feedback: AxisFeedback) {
        self.feedback.insert(axis, feedback);
    }

    /// Record a commanded setpoint for an axis (call when the host emits a move for it).
    pub fn command(&mut self, axis: AxisId, setpoint: f64) {
        self.commanded.insert(axis, setpoint);
    }

    /// Record a **measured** position for an axis, from real feedback (a SIKO scale via
    /// firmware). Only meaningful for a closed-loop axis; it is what makes following-error
    /// computable. Do **not** feed the controller's open-loop pulse estimate here.
    pub fn note_measured(&mut self, axis: AxisId, position: f64) {
        self.measured.insert(axis, position);
    }

    /// Record whether the firmware accepted the last setpoint for an axis. Rejection is
    /// remembered until the next accepted command on that axis.
    pub fn note_firmware(&mut self, axis: AxisId, accepted: bool) {
        if accepted {
            self.rejected.remove(&axis);
        } else {
            self.rejected.insert(axis);
        }
    }

    /// Update the live X/Y position from a telemetry datagram. This is the controller's
    /// **open-loop** estimate — a status display, not feedback — so it does not by itself
    /// make an axis closed-loop or feed following-error.
    pub fn note_telemetry(&mut self, t: Telemetry) {
        self.last_xy = Some(t);
    }

    /// The last known live X/Y position from telemetry, if any. Useful for
    /// move-completion detection; not itself a `MotionProof` field.
    #[must_use]
    pub fn position(&self) -> Option<Telemetry> {
        self.last_xy
    }

    /// Quarantine an axis (Axiom A9). It appears in the proof's `quarantined_axes`.
    pub fn quarantine(&mut self, axis: AxisId) {
        self.quarantined.insert(axis);
    }

    fn feedback_of(&self, axis: AxisId) -> AxisFeedback {
        self.feedback.get(&axis).copied().unwrap_or(AxisFeedback::OpenLoop)
    }

    /// Following-error for an axis: `measured − commanded`, but only for a **closed-loop**
    /// axis that has both values this cycle. `None` everywhere else — an open-loop axis,
    /// or a closed-loop axis whose measurement has not arrived, cannot have an error
    /// computed, and `None` must never be read as "no error".
    fn following_error_of(&self, axis: AxisId) -> Option<f64> {
        if self.feedback_of(axis) != AxisFeedback::Closed {
            return None;
        }
        let measured = self.measured.get(&axis)?;
        let commanded = self.commanded.get(&axis)?;
        Some(measured - commanded)
    }

    /// Produce the [`MotionProof`] for this cycle: one [`AxisProof`] per axis, with the
    /// configured feedback mode and a following-error only where it is genuinely
    /// computable.
    #[must_use]
    pub fn proof(&self) -> MotionProof {
        let axes = AxisId::ALL
            .iter()
            .map(|&axis| AxisProof {
                axis,
                feedback: self.feedback_of(axis),
                commanded_within_workspace: match (self.commanded.get(&axis), self.workspace.get(&axis)) {
                    (Some(&sp), Some(ws)) => ws.contains(sp),
                    // Nothing commanded yet, or no workspace configured: cannot refuse.
                    _ => true,
                },
                following_error: self.following_error_of(axis),
                firmware_accepted_setpoint: !self.rejected.contains(&axis),
            })
            .collect();
        MotionProof {
            axes,
            quarantined_axes: self.quarantined.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ws(axis: AxisId, min: f64, max: f64) -> AxisWorkspace {
        AxisWorkspace { axis, min, max }
    }

    #[test]
    fn axes_default_to_open_loop_with_no_following_error() {
        let p = MotionTracker::default().proof();
        assert_eq!(p.axes.len(), AxisId::ALL.len());
        assert!(p.axes.iter().all(|a| a.feedback == AxisFeedback::OpenLoop));
        assert!(p.axes.iter().all(|a| a.following_error.is_none()));
    }

    #[test]
    fn a_setpoint_outside_the_workspace_is_flagged() {
        let mut t = MotionTracker::new([ws(AxisId::X, -200.0, 200.0)]);
        t.command(AxisId::X, 250.0);
        let x = t.proof().axes.into_iter().find(|a| a.axis == AxisId::X).unwrap();
        assert!(!x.commanded_within_workspace);

        t.command(AxisId::X, 100.0);
        let x = t.proof().axes.into_iter().find(|a| a.axis == AxisId::X).unwrap();
        assert!(x.commanded_within_workspace);
    }

    #[test]
    fn firmware_rejection_and_quarantine_show_up() {
        let mut t = MotionTracker::default();
        t.note_firmware(AxisId::Y, false);
        t.quarantine(AxisId::Z);
        let p = t.proof();
        let y = p.axes.iter().find(|a| a.axis == AxisId::Y).unwrap();
        assert!(!y.firmware_accepted_setpoint);
        assert!(p.quarantined_axes.contains(&AxisId::Z));

        t.note_firmware(AxisId::Y, true);
        let y2 = t.proof().axes.into_iter().find(|a| a.axis == AxisId::Y).unwrap();
        assert!(y2.firmware_accepted_setpoint);
    }

    #[test]
    fn a_closed_loop_axis_computes_following_error_from_measurement() {
        let mut t = MotionTracker::default();
        t.set_feedback(AxisId::X, AxisFeedback::Closed); // SIKO fitted on X
        t.command(AxisId::X, 100.0);

        // Before any measurement arrives: Closed capability, but error not yet computable.
        let x = t.proof().axes.into_iter().find(|a| a.axis == AxisId::X).unwrap();
        assert_eq!(x.feedback, AxisFeedback::Closed);
        assert!(x.following_error.is_none());

        // Measured 100.03 vs commanded 100.00 -> +0.03 following error.
        t.note_measured(AxisId::X, 100.03);
        let x = t.proof().axes.into_iter().find(|a| a.axis == AxisId::X).unwrap();
        assert!((x.following_error.unwrap() - 0.03).abs() < 1e-9);
    }

    #[test]
    fn measurement_on_an_open_loop_axis_never_invents_following_error() {
        let mut t = MotionTracker::default(); // Y stays open-loop
        t.command(AxisId::Y, 50.0);
        t.note_measured(AxisId::Y, 50.5); // fed by mistake — must be ignored
        let y = t.proof().axes.into_iter().find(|a| a.axis == AxisId::Y).unwrap();
        assert_eq!(y.feedback, AxisFeedback::OpenLoop);
        assert!(y.following_error.is_none());
    }

    #[test]
    fn telemetry_is_a_display_not_feedback() {
        let mut t = MotionTracker::default();
        t.set_feedback(AxisId::X, AxisFeedback::Closed);
        t.command(AxisId::X, 9.0);
        t.note_telemetry(Telemetry { x_mm: 9.17, y_mm: 4.21 });
        // telemetry updates the display, but is not a measurement -> still no error.
        assert_eq!(t.position().map(|p| p.x_mm), Some(9.17));
        let x = t.proof().axes.into_iter().find(|a| a.axis == AxisId::X).unwrap();
        assert!(x.following_error.is_none());
    }
}
