//! Producing the contract's [`MotionProof`] from the controller's telemetry and the
//! host's own record of what it commanded.
//!
//! **Honest feedback model.** This machine has no encoder feedback to the controller
//! (`docs/firmware-findings.md §5`): the firmware tracks position by counting the pulses
//! it generated itself. So the `:6666` telemetry (`x,<X>,<Y>,s`) is the controller's own
//! open-loop estimate, **not** an independent measurement. Every axis is therefore
//! reported [`AxisFeedback::OpenLoop`] and `following_error` is `None` — treating the
//! telemetry as feedback would claim a following-error detection this hardware cannot do.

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

/// Tracks commanded setpoints, firmware acceptance, quarantine, and live telemetry, and
/// produces a [`MotionProof`] each cycle. Holds no socket — the receive loop feeds it —
/// so it is fully host-testable.
#[derive(Debug, Clone, Default)]
pub struct MotionTracker {
    workspace: BTreeMap<AxisId, AxisWorkspace>,
    commanded: BTreeMap<AxisId, f64>,
    rejected: BTreeSet<AxisId>,
    quarantined: BTreeSet<AxisId>,
    last_xy: Option<Telemetry>,
}

impl MotionTracker {
    /// A tracker with the given per-axis workspaces. Axes without a workspace cannot have
    /// their commanded setpoint refused on workspace grounds.
    #[must_use]
    pub fn new(workspaces: impl IntoIterator<Item = AxisWorkspace>) -> Self {
        Self {
            workspace: workspaces.into_iter().map(|w| (w.axis, w)).collect(),
            ..Self::default()
        }
    }

    /// Record a commanded setpoint for an axis (call when the host emits a move for it).
    pub fn command(&mut self, axis: AxisId, setpoint: f64) {
        self.commanded.insert(axis, setpoint);
    }

    /// Record whether the firmware accepted the last setpoint for an axis (from a `d`/`k`
    /// ack vs. an error response, once those are decoded). Rejection is remembered until
    /// the next accepted command on that axis.
    pub fn note_firmware(&mut self, axis: AxisId, accepted: bool) {
        if accepted {
            self.rejected.remove(&axis);
        } else {
            self.rejected.insert(axis);
        }
    }

    /// Update the live X/Y position from a telemetry datagram (see [`Telemetry`]).
    pub fn note_telemetry(&mut self, t: Telemetry) {
        self.last_xy = Some(t);
    }

    /// The last known live X/Y position, if any telemetry has arrived. Useful for
    /// move-completion detection; not itself a `MotionProof` field.
    #[must_use]
    pub fn position(&self) -> Option<Telemetry> {
        self.last_xy
    }

    /// Quarantine an axis (Axiom A9). It appears in the proof's `quarantined_axes`.
    pub fn quarantine(&mut self, axis: AxisId) {
        self.quarantined.insert(axis);
    }

    /// Produce the [`MotionProof`] for this cycle: one [`AxisProof`] per axis, every one
    /// `OpenLoop` with `following_error = None` (the honest model for this machine).
    #[must_use]
    pub fn proof(&self) -> MotionProof {
        let axes = AxisId::ALL
            .iter()
            .map(|&axis| AxisProof {
                axis,
                feedback: AxisFeedback::OpenLoop,
                commanded_within_workspace: match (self.commanded.get(&axis), self.workspace.get(&axis)) {
                    (Some(&sp), Some(ws)) => ws.contains(sp),
                    // Nothing commanded yet, or no workspace configured: cannot refuse.
                    _ => true,
                },
                following_error: None,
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
    fn every_axis_is_open_loop_with_no_following_error() {
        let p = MotionTracker::default().proof();
        assert_eq!(p.axes.len(), AxisId::ALL.len());
        assert!(p.axes.iter().all(|a| a.feedback == AxisFeedback::OpenLoop));
        assert!(p.axes.iter().all(|a| a.following_error.is_none()));
    }

    #[test]
    fn a_setpoint_outside_the_workspace_is_flagged() {
        let mut t = MotionTracker::new([ws(AxisId::X, -200.0, 200.0)]);
        t.command(AxisId::X, 250.0); // out of bounds
        let x = t.proof().axes.into_iter().find(|a| a.axis == AxisId::X).unwrap();
        assert!(!x.commanded_within_workspace);

        t.command(AxisId::X, 100.0); // back in bounds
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

        t.note_firmware(AxisId::Y, true); // recovered
        let y2 = t.proof().axes.into_iter().find(|a| a.axis == AxisId::Y).unwrap();
        assert!(y2.firmware_accepted_setpoint);
    }

    #[test]
    fn telemetry_position_is_tracked_but_is_not_feedback() {
        let mut t = MotionTracker::default();
        assert!(t.position().is_none());
        t.note_telemetry(Telemetry { x_mm: 9.17, y_mm: 4.21 });
        assert_eq!(t.position().map(|p| p.x_mm), Some(9.17));
        // still OpenLoop, still no following-error
        assert!(t.proof().axes.iter().all(|a| a.following_error.is_none()));
    }
}
