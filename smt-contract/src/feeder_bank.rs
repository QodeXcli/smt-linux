//! Live feeder calibration, pick-Z depth (in motor steps), and automatic invalidation
//! when a feeder is swapped, reloaded, bounced (`jt`), or fails repeatedly.
//!
//! Mirrors [`crate::head::HeadBank`]: the job file's embedded feeder table is only a
//! snapshot of intent (`smt_job::feeder_map`), never an authoritative calibration.
//!
//! # ⚠ Standing safety residuals
//!
//! Neither STM32 controller enforces travel limits (`NoControllerSideTravelLimit`), the
//! head board Z scale is unvalidated (`CLAUDE.md`), and the E-stop is single-channel,
//! unmonitored, unguarded, and requires a person's hand. Pick depth is therefore modelled
//! directly in **motor steps** (`PickDepth::TaughtSteps`) — matching `00<steps><A..N>` on
//! `:2000` and `focus_z_steps` — with a hard per-slot ceiling, and refuses to pick while
//! untaught or invalidated.
//!
//! # The legacy pick depth is a seed, never an authority
//!
//! `fdsj.txt` column 6 carries a legacy pick depth in millimetres
//! (`legacy_pick_z_mm`, `-15..-27`). That value is **unvalidated legacy data**:
//! the head board takes Z in motor steps and the Z mm-to-steps factor (claimed
//! `100 pulses/mm`) has not been ruler-verified on the machine, so the mm value
//! must never be converted into a motion target. It is a seed for the
//! pick-depth teach only. A slot whose depth was never taught is
//! [`PickDepth::NotTaught`], and [`FeederBank::admits`] refuses it.

use std::collections::BTreeMap;

use crate::pneumatic::HeadId;
use serde::{Deserialize, Serialize};

/// Consecutive pick failures that automatically invalidate a slot (Axiom A9).
pub const DEFAULT_MAX_CONSECUTIVE_FAILURES: u8 = 3;

/// Why a feeder slot's calibration was invalidated and must be re-taught before picking.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum InvalidationReason {
    /// Physical feeder cartridge was swapped or removed from the bank.
    FeederReplaced,
    /// Tape reel was spliced/reloaded on the same feeder (pocket centre or tape thickness may shift).
    ReelReloaded,
    /// Inbound `jt` (`飞达弹起保护`, feeder bounce protection) tripped on `:6666`.
    FeederBounceTripped,
    /// Consecutive vacuum-drop or empty-vision pick failures exceeded the threshold (Axiom A9).
    ConsecutivePickFailures {
        /// Number of consecutive failed picks that triggered quarantine.
        failures: u8,
    },
    /// Operator explicitly invalidated the slot for re-teaching.
    OperatorRequested {
        /// Operator identifier.
        by: String,
    },
}

impl InvalidationReason {
    /// One line an operator can act on.
    #[must_use]
    pub fn describe(&self) -> String {
        match self {
            Self::FeederReplaced => {
                "feeder cartridge was swapped or removed".to_owned()
            }
            Self::ReelReloaded => "tape reel was spliced or reloaded".to_owned(),
            Self::FeederBounceTripped => {
                "feeder bounce protection (jt) tripped".to_owned()
            }
            Self::ConsecutivePickFailures { failures } => {
                format!("{failures} consecutive pick failures — quarantined")
            }
            Self::OperatorRequested { by } => {
                format!("operator {by} invalidated the slot for re-teaching")
            }
        }
    }
}

/// Measured Z pick depth for a feeder slot, in **head-board motor steps**.
///
/// Storing steps directly avoids relying on the unvalidated legacy Z mm-scale (`100 pulses/mm`).
/// Per-head trims account for tip-length differences across heads 1..12 (e.g. 501 vs 503 vs 505).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum PickDepth {
    /// Never taught on this machine. [`FeederBank::admits`] refuses every pick.
    NotTaught,
    /// Taught on the physical machine for this feeder/tape height.
    TaughtSteps {
        /// Baseline Z descent from Z-zero in motor steps (e.g. `1500` steps).
        baseline_steps: i64,
        /// Hard software ceiling in motor steps: the deepest permitted
        /// absolute step. On this machine the step decreases as the nozzle
        /// descends (`descend_sign = -1`, 2026-09-12 incident), so this is
        /// more negative than `baseline_steps`; a commanded step below it
        /// refuses (see [`PickDepth::resolve_steps`]).
        max_safe_steps: i64,
        /// Optional per-head fine step trim (`head_id -> delta_steps`) for nozzle length delta.
        per_head_trim_steps: BTreeMap<HeadId, i64>,
        /// Whether vacuum seal was confirmed at this depth during teaching.
        vacuum_verified: bool,
    },
}

impl PickDepth {
    /// Resolve the exact Z motor step for `head`, checking the hard safety ceiling.
    ///
    /// ⚠ Deviation from the spec this module was drafted from: the draft's
    /// check was `target <= max_safe_steps`, which assumes the commanded step
    /// *increases* as the nozzle descends (the HMI jog frame, `+50`/`+10`
    /// steps down). On this machine the fitted `descend_sign` is `-1` — the
    /// axis step **decreases** as the nozzle descends (2026-09-12 incident:
    /// `z,<pulses>,s` decreased while nozzles descended) — so the ceiling is
    /// a floor in absolute steps: the target must not go *below*
    /// `max_safe_steps` (deeper = more negative). With the draft's `<=`, a
    /// normally-taught depth would refuse and an over-deep target would pass
    /// — the ceiling inverted, which is exactly the wrong direction for a
    /// safety check. `max_safe_steps` is therefore the **deepest permitted
    /// absolute step** (more negative than the baseline), and a trim that
    /// would push past it refuses.
    #[must_use]
    pub fn resolve_steps(&self, head: HeadId) -> Option<i64> {
        match self {
            PickDepth::NotTaught => None,
            PickDepth::TaughtSteps { baseline_steps, max_safe_steps, per_head_trim_steps, .. } => {
                let trim = per_head_trim_steps.get(&head).copied().unwrap_or(0);
                let target = baseline_steps.checked_add(trim)?;
                if target >= *max_safe_steps {
                    Some(target)
                } else {
                    None
                }
            }
        }
    }
}

/// Measured pick pose and provenance for one feeder slot.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum FeederCalibration {
    /// Slot has never been measured by this software. Legacy `fdsj.txt` coordinates are a
    /// seed for the top camera only, never a substitute.
    NotMeasured,
    /// Measured against `TopMark` camera (XY) and taught on the head board (Z steps).
    Measured {
        /// Authoritative pick X in machine millimetres.
        pick_x_mm: f64,
        /// Authoritative pick Y in machine millimetres.
        pick_y_mm: f64,
        /// Pick Z depth in head-board motor steps.
        pick_depth: PickDepth,
        /// UTC milliseconds when calibration completed.
        at_unix_millis: i64,
        /// Who/what calibrated it (`"top_sprocket_auto"` or `"operator:<id>"`).
        calibrated_by: String,
    },
    /// Previously measured, then invalidated by a physical event; retains last XY as a
    /// camera search seed for fast re-teaching, but blocks production picks.
    Invalidated {
        /// Why the prior calibration is no longer trusted.
        reason: InvalidationReason,
        /// Previous X (seed for re-teaching only).
        last_x_mm: f64,
        /// Previous Y (seed for re-teaching only).
        last_y_mm: f64,
        /// UTC milliseconds when invalidation occurred.
        at_unix_millis: i64,
    },
}

/// Live state of one physical feeder slot (1..=80).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FeederSlotState {
    /// 1-based slot number matching `fdsj.txt`.
    pub slot: u8,
    /// Optional physical feeder cartridge ID/barcode (detects cartridge swaps).
    pub feeder_serial: Option<String>,
    /// Currently loaded part/package label (cross-checked against the active job).
    pub loaded_part: Option<String>,
    /// Legacy seed XY from `fdsj.txt` / job snapshot — seed only, never drives a pick directly.
    pub legacy_seed_xy_mm: Option<(f64, f64)>,
    /// Live calibration state.
    pub calibration: FeederCalibration,
    /// Consecutive pick failures since last successful pick.
    pub consecutive_failures: u8,
    /// Failure count that automatically invalidates this slot (e.g. `3`).
    pub max_consecutive_failures: u8,
}

impl FeederSlotState {
    /// A fresh, unmeasured slot seeded from the job's feeder table: the table
    /// XY is the camera search seed, never a pick target.
    #[must_use]
    pub fn seeded(
        slot: u8,
        legacy_seed_xy_mm: Option<(f64, f64)>,
        loaded_part: Option<String>,
    ) -> Self {
        Self {
            slot,
            feeder_serial: None,
            loaded_part,
            legacy_seed_xy_mm,
            calibration: FeederCalibration::NotMeasured,
            consecutive_failures: 0,
            max_consecutive_failures: DEFAULT_MAX_CONSECUTIVE_FAILURES,
        }
    }
}

/// Authoritative pick coordinates handed to motion only after [`FeederBank::admits`] passes.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AuthoritativePick {
    /// Machine X, millimetres (for `ZMC303X`).
    pub x_mm: f64,
    /// Machine Y, millimetres (for `ZMC303X`).
    pub y_mm: f64,
    /// Head Z target, motor steps (for head board `:2000`).
    pub z_steps: i64,
}

/// Actionable refusal explaining why a feeder slot may not be picked from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum FeederRefusal {
    /// Slot number does not exist in the bank.
    UnknownSlot(u8),
    /// Slot has no part loaded.
    EmptySlot(u8),
    /// Loaded part does not match what the job expects on this slot.
    PartMismatch {
        /// Slot number.
        slot: u8,
        /// Part named by the job.
        expected: String,
        /// Part currently recorded in the slot.
        loaded: String,
    },
    /// Slot has never been measured against the camera.
    NotCalibrated(u8),
    /// Slot calibration was invalidated and must be re-taught.
    Invalidated {
        /// Slot number.
        slot: u8,
        /// Why it was invalidated.
        reason: InvalidationReason,
    },
    /// XY is calibrated, but Z pick depth is untaught or exceeds `max_safe_steps` for this head.
    PickDepthNotReady {
        /// Slot number.
        slot: u8,
        /// Head requesting the pick.
        head: HeadId,
    },
}

impl FeederRefusal {
    /// The slot the refusal is about.
    #[must_use]
    pub fn slot(&self) -> u8 {
        match self {
            Self::UnknownSlot(s)
            | Self::EmptySlot(s)
            | Self::NotCalibrated(s)
            | Self::PickDepthNotReady { slot: s, .. }
            | Self::PartMismatch { slot: s, .. }
            | Self::Invalidated { slot: s, .. } => *s,
        }
    }

    /// One line an operator can act on.
    #[must_use]
    pub fn describe(&self) -> String {
        match self {
            Self::UnknownSlot(s) => format!("feeder slot {s} does not exist in the bank"),
            Self::EmptySlot(s) => format!("feeder slot {s} has no part loaded"),
            Self::PartMismatch { slot, expected, loaded } => format!(
                "feeder slot {slot} loads {loaded} but the job expects {expected} — re-teach after the swap"
            ),
            Self::NotCalibrated(s) => format!(
                "feeder slot {s} has never been measured against the camera — teach it before picking"
            ),
            Self::Invalidated { slot, reason } => format!(
                "feeder slot {slot} calibration invalidated ({}), re-teach before picking",
                reason.describe()
            ),
            Self::PickDepthNotReady { slot, head } => format!(
                "feeder slot {slot}: pick depth not taught (or above the safe ceiling) for head {}",
                head.0
            ),
        }
    }
}

/// Live bank of all physical feeders, gating every pick before motion is commanded.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct FeederBank {
    slots: BTreeMap<u8, FeederSlotState>,
}

impl FeederBank {
    /// Insert or replace a slot record.
    pub fn upsert(&mut self, state: FeederSlotState) {
        self.slots.insert(state.slot, state);
    }

    /// Look up a slot.
    #[must_use]
    pub fn get(&self, slot: u8) -> Option<&FeederSlotState> {
        self.slots.get(&slot)
    }

    /// Every slot, in slot order.
    pub fn slots(&self) -> impl Iterator<Item = &FeederSlotState> {
        self.slots.values()
    }

    /// Every slot that cannot pick right now — never measured, or invalidated.
    /// The work list for the teach routines.
    pub fn awaiting_calibration(&self) -> impl Iterator<Item = &FeederSlotState> {
        self.slots.values().filter(|s| {
            matches!(
                s.calibration,
                FeederCalibration::NotMeasured | FeederCalibration::Invalidated { .. }
            )
        })
    }

    /// Gate every pick: verifies slot identity, part match, live calibration, and safe Z
    /// pick steps for `head`. Never falls back to `legacy_seed_xy_mm`.
    ///
    /// # Errors
    /// [`FeederRefusal`] naming the exact condition the operator or auto-teach must clear.
    pub fn admits(
        &self,
        slot: u8,
        expected_part: &str,
        head: HeadId,
    ) -> Result<AuthoritativePick, FeederRefusal> {
        let st = self.slots.get(&slot).ok_or(FeederRefusal::UnknownSlot(slot))?;
        let loaded = st.loaded_part.as_deref().ok_or(FeederRefusal::EmptySlot(slot))?;
        if loaded != expected_part {
            return Err(FeederRefusal::PartMismatch {
                slot,
                expected: expected_part.to_owned(),
                loaded: loaded.to_owned(),
            });
        }
        match &st.calibration {
            FeederCalibration::NotMeasured => Err(FeederRefusal::NotCalibrated(slot)),
            FeederCalibration::Invalidated { reason, .. } => {
                Err(FeederRefusal::Invalidated { slot, reason: reason.clone() })
            }
            FeederCalibration::Measured { pick_x_mm, pick_y_mm, pick_depth, .. } => {
                let z_steps = pick_depth
                    .resolve_steps(head)
                    .ok_or(FeederRefusal::PickDepthNotReady { slot, head })?;
                Ok(AuthoritativePick { x_mm: *pick_x_mm, y_mm: *pick_y_mm, z_steps })
            }
        }
    }

    /// Record a measured pick point for a slot. A previously taught depth is
    /// preserved: re-measuring XY must not wipe the depth. A slot that was
    /// invalidated becomes measured again only through this call.
    ///
    /// Returns `false` (and records nothing) when the slot is unknown.
    pub fn record_measurement(
        &mut self,
        slot: u8,
        pick_x_mm: f64,
        pick_y_mm: f64,
        at_unix_millis: i64,
        calibrated_by: &str,
    ) -> bool {
        let Some(st) = self.slots.get_mut(&slot) else {
            return false;
        };
        let depth = match &st.calibration {
            FeederCalibration::Measured { pick_depth, .. } => pick_depth.clone(),
            FeederCalibration::NotMeasured | FeederCalibration::Invalidated { .. } => {
                PickDepth::NotTaught
            }
        };
        st.calibration = FeederCalibration::Measured {
            pick_x_mm,
            pick_y_mm,
            pick_depth: depth,
            at_unix_millis,
            calibrated_by: calibrated_by.to_owned(),
        };
        st.consecutive_failures = 0;
        true
    }

    /// Record a taught pick depth for a slot whose XY is already measured.
    /// Refuses (returns `false`, records nothing) when the slot is unknown or
    /// its XY is not measured — a depth without a measured pick point is not
    /// a calibration.
    pub fn record_depth(
        &mut self,
        slot: u8,
        depth: PickDepth,
        at_unix_millis: i64,
    ) -> bool {
        let Some(st) = self.slots.get_mut(&slot) else {
            return false;
        };
        let FeederCalibration::Measured { pick_x_mm, pick_y_mm, calibrated_by, .. } =
            &st.calibration
        else {
            return false;
        };
        let (pick_x_mm, pick_y_mm, calibrated_by) =
            (*pick_x_mm, *pick_y_mm, calibrated_by.clone());
        st.calibration = FeederCalibration::Measured {
            pick_x_mm,
            pick_y_mm,
            pick_depth: depth,
            at_unix_millis,
            calibrated_by,
        };
        st.consecutive_failures = 0;
        true
    }

    /// Invalidate one slot's calibration (e.g. on feeder swap or reel reload).
    pub fn invalidate_slot(
        &mut self,
        slot: u8,
        reason: InvalidationReason,
        at_unix_millis: i64,
    ) -> bool {
        let Some(st) = self.slots.get_mut(&slot) else {
            return false;
        };
        let (last_x, last_y) = match &st.calibration {
            FeederCalibration::Measured { pick_x_mm, pick_y_mm, .. } => (*pick_x_mm, *pick_y_mm),
            FeederCalibration::Invalidated { last_x_mm, last_y_mm, .. } => (*last_x_mm, *last_y_mm),
            FeederCalibration::NotMeasured => st.legacy_seed_xy_mm.unwrap_or((0.0, 0.0)),
        };
        st.calibration = FeederCalibration::Invalidated {
            reason,
            last_x_mm: last_x,
            last_y_mm: last_y,
            at_unix_millis,
        };
        true
    }

    /// Record a feeder swap/reload; if either `new_serial` or `new_part` changed,
    /// automatically invalidates the slot's calibration.
    pub fn notify_slot_loaded(
        &mut self,
        slot: u8,
        new_serial: Option<String>,
        new_part: Option<String>,
        at_unix_millis: i64,
    ) {
        let Some(st) = self.slots.get_mut(&slot) else {
            return;
        };
        let serial_changed = st.feeder_serial != new_serial;
        let part_changed = st.loaded_part != new_part;
        st.feeder_serial = new_serial;
        st.loaded_part = new_part;
        st.consecutive_failures = 0;

        if serial_changed {
            self.invalidate_slot(slot, InvalidationReason::FeederReplaced, at_unix_millis);
        } else if part_changed {
            self.invalidate_slot(slot, InvalidationReason::ReelReloaded, at_unix_millis);
        }
    }

    /// Record a pick failure; automatically invalidates the slot once
    /// `max_consecutive_failures` is reached.
    pub fn note_pick_failure(&mut self, slot: u8, at_unix_millis: i64) -> bool {
        let Some(st) = self.slots.get_mut(&slot) else {
            return false;
        };
        st.consecutive_failures = st.consecutive_failures.saturating_add(1);
        let tripped = st.consecutive_failures >= st.max_consecutive_failures.max(1);
        let failures = st.consecutive_failures;
        if tripped {
            self.invalidate_slot(
                slot,
                InvalidationReason::ConsecutivePickFailures { failures },
                at_unix_millis,
            );
        }
        tripped
    }

    /// Reset failure streak after a clean pick.
    pub fn note_pick_success(&mut self, slot: u8) {
        if let Some(st) = self.slots.get_mut(&slot) {
            st.consecutive_failures = 0;
        }
    }

    /// Invalidate every calibrated slot when `jt` (feeder bounce protection) trips and the
    /// exact bounced slot is not named by the board. Returns `true` when at
    /// least one slot was invalidated.
    pub fn invalidate_all_on_bounce(&mut self, at_unix_millis: i64) -> bool {
        let keys: Vec<u8> = self.slots.keys().copied().collect();
        let mut changed = false;
        for slot in keys {
            changed |= self.invalidate_slot(slot, InvalidationReason::FeederBounceTripped, at_unix_millis);
        }
        changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn depth(baseline: i64, max_safe: i64) -> PickDepth {
        PickDepth::TaughtSteps {
            baseline_steps: baseline,
            max_safe_steps: max_safe,
            per_head_trim_steps: BTreeMap::new(),
            vacuum_verified: true,
        }
    }

    fn bank_with_measured(slot: u8, part: &str, depth: PickDepth) -> FeederBank {
        let mut bank = FeederBank::default();
        let mut st = FeederSlotState::seeded(slot, Some((-100.0, -400.0)), Some(part.to_owned()));
        // The cartridge is known from the start: a first sighting of a serial
        // is not a swap.
        st.feeder_serial = Some("FEED-1".to_owned());
        st.calibration = FeederCalibration::Measured {
            pick_x_mm: -99.7,
            pick_y_mm: -400.2,
            pick_depth: depth,
            at_unix_millis: 1_700_000_000_000,
            calibrated_by: "test".to_owned(),
        };
        bank.upsert(st);
        bank
    }

    #[test]
    fn the_gate_refuses_everything_until_a_slot_is_measured_and_taught() {
        let mut bank = FeederBank::default();
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Err(FeederRefusal::UnknownSlot(16))
        );
        bank.upsert(FeederSlotState::seeded(16, Some((-100.0, -400.0)), None));
        assert_eq!(bank.admits(16, "R4K7", HeadId(4)), Err(FeederRefusal::EmptySlot(16)));
        bank.upsert(FeederSlotState::seeded(
            16,
            Some((-100.0, -400.0)),
            Some("R4K7".to_owned()),
        ));
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Err(FeederRefusal::NotCalibrated(16))
        );
        // Measured XY but no depth: still refused.
        assert!(bank.record_measurement(16, -99.7, -400.2, 1, "test"));
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Err(FeederRefusal::PickDepthNotReady { slot: 16, head: HeadId(4) })
        );
        // Taught depth: the gate passes with the authoritative pick.
        assert!(bank.record_depth(16, depth(-50, -60), 2));
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Ok(AuthoritativePick { x_mm: -99.7, y_mm: -400.2, z_steps: -50 })
        );
    }

    #[test]
    fn a_part_mismatch_is_refused_and_named() {
        let bank = bank_with_measured(16, "R4K7", depth(-50, -60));
        assert_eq!(
            bank.admits(16, "R9K9", HeadId(4)),
            Err(FeederRefusal::PartMismatch {
                slot: 16,
                expected: "R9K9".to_owned(),
                loaded: "R4K7".to_owned(),
            })
        );
        assert!(bank
            .admits(16, "R9K9", HeadId(4))
            .expect_err("mismatch")
            .describe()
            .contains("R9K9"));
    }

    #[test]
    fn the_hard_ceiling_refuses_a_trim_that_would_descend_past_it() {
        // Baseline -50, deepest allowed -60 (down is decreasing steps here).
        let mut d = depth(-50, -60);
        if let PickDepth::TaughtSteps { per_head_trim_steps, .. } = &mut d {
            per_head_trim_steps.insert(HeadId(4), -15);
        }
        // -50 + (-15) = -65 is past the -60 ceiling: resolve refuses rather
        // than commanding it.
        assert_eq!(d.resolve_steps(HeadId(4)), None);
        // A trim landing exactly on the ceiling resolves.
        let mut d2 = depth(-50, -60);
        if let PickDepth::TaughtSteps { per_head_trim_steps, .. } = &mut d2 {
            per_head_trim_steps.insert(HeadId(4), -10);
        }
        assert_eq!(d2.resolve_steps(HeadId(4)), Some(-60));
        // A trim toward shallower always resolves.
        let mut d3 = depth(-50, -60);
        if let PickDepth::TaughtSteps { per_head_trim_steps, .. } = &mut d3 {
            per_head_trim_steps.insert(HeadId(4), 5);
        }
        assert_eq!(d3.resolve_steps(HeadId(4)), Some(-45));
        // Untaught resolves to nothing.
        assert_eq!(PickDepth::NotTaught.resolve_steps(HeadId(4)), None);
    }

    #[test]
    fn a_cartridge_swap_and_a_reel_reload_both_invalidate() {
        let mut bank = bank_with_measured(16, "R4K7", depth(-50, -60));
        // Same serial, same part: nothing changes.
        bank.notify_slot_loaded(16, Some("FEED-1".to_owned()), Some("R4K7".to_owned()), 10);
        assert!(bank.admits(16, "R4K7", HeadId(4)).is_ok());
        // Cartridge swapped (serial changes): FeederReplaced.
        bank.notify_slot_loaded(16, Some("FEED-2".to_owned()), Some("R4K7".to_owned()), 11);
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Err(FeederRefusal::Invalidated {
                slot: 16,
                reason: InvalidationReason::FeederReplaced
            })
        );
        // Re-teach, then reload the same cartridge with a different part.
        assert!(bank.record_measurement(16, -99.7, -400.2, 12, "test"));
        assert!(bank.record_depth(16, depth(-50, -60), 13));
        bank.notify_slot_loaded(16, Some("FEED-2".to_owned()), Some("C1uF".to_owned()), 14);
        assert_eq!(
            bank.admits(16, "C1uF", HeadId(4)),
            Err(FeederRefusal::Invalidated {
                slot: 16,
                reason: InvalidationReason::ReelReloaded
            })
        );
        // The invalidated slot keeps its last XY as a re-teach seed.
        let st = bank.get(16).expect("slot 16");
        assert!(matches!(
            st.calibration,
            FeederCalibration::Invalidated { last_x_mm: -99.7, last_y_mm: -400.2, .. }
        ));
    }

    #[test]
    fn three_consecutive_failures_quarantine_the_slot() {
        let mut bank = bank_with_measured(16, "R4K7", depth(-50, -60));
        assert!(!bank.note_pick_failure(16, 10));
        assert!(!bank.note_pick_failure(16, 11));
        assert_eq!(bank.get(16).expect("slot").consecutive_failures, 2);
        // The third failure trips the quarantine.
        assert!(bank.note_pick_failure(16, 12));
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Err(FeederRefusal::Invalidated {
                slot: 16,
                reason: InvalidationReason::ConsecutivePickFailures { failures: 3 }
            })
        );
        // A success resets the streak — but only a re-teach clears the
        // invalidation itself, and the depth was voided with it, so XY and
        // depth are both re-taught.
        bank.note_pick_success(16);
        assert_eq!(bank.get(16).expect("slot").consecutive_failures, 0);
        assert!(bank.admits(16, "R4K7", HeadId(4)).is_err());
        assert!(bank.record_measurement(16, -99.7, -400.2, 13, "test"));
        assert!(bank.record_depth(16, depth(-50, -60), 14));
        assert!(bank.admits(16, "R4K7", HeadId(4)).is_ok());
    }

    #[test]
    fn a_bounce_invalidates_every_slot_because_jt_names_none() {
        let mut bank = bank_with_measured(16, "R4K7", depth(-50, -60));
        bank.upsert({
            let mut st =
                FeederSlotState::seeded(18, Some((-200.0, -400.0)), Some("C1uF".to_owned()));
            st.calibration = FeederCalibration::Measured {
                pick_x_mm: -199.8,
                pick_y_mm: -400.1,
                pick_depth: depth(-60, -70),
                at_unix_millis: 1_700_000_000_000,
                calibrated_by: "test".to_owned(),
            };
            st
        });
        bank.invalidate_all_on_bounce(20);
        for (slot, part) in [(16, "R4K7"), (18, "C1uF")] {
            assert_eq!(
                bank.admits(slot, part, HeadId(4)),
                Err(FeederRefusal::Invalidated {
                    slot,
                    reason: InvalidationReason::FeederBounceTripped
                })
            );
        }
    }

    #[test]
    fn re_measuring_xy_preserves_a_taught_depth() {
        let mut bank = bank_with_measured(16, "R4K7", depth(-50, -60));
        assert!(bank.record_measurement(16, -99.8, -400.1, 30, "re-teach"));
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Ok(AuthoritativePick { x_mm: -99.8, y_mm: -400.1, z_steps: -50 })
        );
    }

    #[test]
    fn a_depth_without_a_measured_xy_is_not_a_calibration() {
        let mut bank = FeederBank::default();
        bank.upsert(FeederSlotState::seeded(16, Some((-100.0, -400.0)), Some("R4K7".to_owned())));
        assert!(!bank.record_depth(16, depth(-50, -60), 1), "XY unmeasured");
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(4)),
            Err(FeederRefusal::NotCalibrated(16))
        );
    }

    #[test]
    fn the_work_list_is_the_unmeasured_and_invalidated_slots() {
        let mut bank = bank_with_measured(16, "R4K7", depth(-50, -60));
        bank.upsert(FeederSlotState::seeded(18, Some((-200.0, -400.0)), Some("C1uF".to_owned())));
        bank.invalidate_slot(16, InvalidationReason::OperatorRequested { by: "op".into() }, 5);
        let waiting: Vec<u8> = bank.awaiting_calibration().map(|s| s.slot).collect();
        assert_eq!(waiting, vec![16, 18]);
        assert_eq!(bank.slots().count(), 2);
    }

    #[test]
    fn every_refusal_says_something_actionable() {
        for r in [
            FeederRefusal::EmptySlot(16),
            FeederRefusal::PartMismatch {
                slot: 16,
                expected: "R9K9".into(),
                loaded: "R4K7".into(),
            },
            FeederRefusal::NotCalibrated(16),
            FeederRefusal::Invalidated { slot: 16, reason: InvalidationReason::FeederReplaced },
            FeederRefusal::PickDepthNotReady { slot: 16, head: HeadId(4) },
        ] {
            assert!(!r.describe().is_empty(), "{r:?} must describe itself");
            assert_eq!(r.slot(), 16, "{r:?} names its slot");
        }
        assert_eq!(FeederRefusal::UnknownSlot(99).slot(), 99);
        assert!(!FeederRefusal::UnknownSlot(99).describe().is_empty());
    }
}
