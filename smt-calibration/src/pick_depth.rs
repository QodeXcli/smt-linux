//! Pick-depth teach: determine, per (feeder, head), the Z motor steps a nozzle
//! descends to to pick a part — and verify the pick before recording it.
//!
//! # How a depth is taught
//!
//! 1. Park the head at the safe height, move the gantry to the feeder's
//!    calibrated pick point (table XY + per-slot delta, when measured).
//! 2. Pocket check (top camera): a part must be present at the pick point.
//!    No teaching on an empty pocket.
//! 3. Open the vacuum valve for this head's nozzle.
//! 4. Descend in small steps. At each candidate depth:
//!    - **With a vacuum probe:** poll the shared switch through
//!      [`VacuumSwitch::evaluate`] at single-head breadth. `SeatedConfirmed`
//!      is per-part authoritative and ends the search. `NotSeated` means
//!      descend further. `Nominal` means keep polling within the grace.
//!    - **Without a vacuum probe** (the link path for the switch reading is
//!      not decoded yet — see `smt-link/src/vacuum.rs`): retract to safe,
//!      move the gantry to the bottom-camera station, and check the tip.
//!      A part on the tip ends the search.
//!    - **With both** (the default when a station is provided): vacuum ends
//!      the search, and the tip check then confirms it. Contradictory
//!      evidence (vacuum seated, no part on the tip) refuses and reports.
//! 5. On every exit — success or failure — the vacuum valve is closed and the
//!    head retracts to the safe height. A part stays on the nozzle after a
//!    successful teach: there is no reject station yet, so the operator
//!    clears it.
//!
//! # ⚠ Descent direction
//!
//! Down is **decreasing** steps by default: the 2026-09-12 parameter-upload
//! incident records nozzles descending while `z,<pulses>,s` *decreased*. The
//! sign is configurable ([`PickDepthConfig::descend_sign`]) because the
//! head-datagram integer and the telemetry pulses sharing a scale is an
//! assumption — if a jog test on the machine shows the opposite, set it to
//! `+1` rather than arguing with the machine.
//!
//! # ⚠ Bounds
//!
//! The search never probes below the soft limits and never past
//! `max_descent_steps` below the safe height. The recorded depth is the first
//! depth that grips; the executor descends to exactly that depth, never below
//! it + [`PICK_OVERSHOOT_MARGIN_STEPS`].

use std::time::Duration;

use smt_contract::feeder_bank::PickDepth;
use smt_contract::pneumatic::{
    HeadId, PickBreadth, PickPhase, SwitchVerdict, VacuumSwitch, VacuumSwitchReading,
};
use smt_contract::time::{CycleStamp, DurationNs, TimePoint};
use smt_job::feeder_map::FeederAssignment;
use smt_link::topology::MachineRouter;
use smt_link::udp::{HeadValve, NozzleIndex, ValveBankId, ValveSignal};
use smt_vision::frame::StepFocusAxis;

use crate::axis::move_gantry_to;
use crate::measurer::{PositionMeasurer, TipChecker, VacuumProbe, ValveControl};
use crate::types::PickVerification;

/// How far below the taught depth the executor may ever descend, motor steps.
///
/// The teach records the first depth that grips; the executor descends to
/// exactly that depth, never below it + this margin. A margin, not a target:
/// descending deeper than the measured grip point is how a nozzle is driven
/// into a tape or a board.
pub const PICK_OVERSHOOT_MARGIN_STEPS: i64 = 10;

/// Configuration for [`teach_pick_depth`].
#[derive(Debug, Clone, Copy)]
pub struct PickDepthConfig {
    /// Z descent increment per probe step, motor steps. Default 10.
    pub step_increment_steps: i64,
    /// Maximum descent below the safe height in one teach, motor steps.
    /// Default 2000 — operator-set; must stay inside the soft limits.
    pub max_descent_steps: i64,
    /// Hard ceiling for the taught depth, absolute motor steps in the axis
    /// frame: the deepest the teach may ever probe, and the `deepest_safe_steps`
    /// recorded on the taught depth. `None` means no operator ceiling — the
    /// taught depth itself becomes the ceiling, so nothing may ever descend
    /// deeper than the measured grip point. The CLI passes the operator's
    /// `--deepest-safe-z-steps`; the library refuses to invent one. The
    /// value must have the descent sign (negative with `descend_sign = -1`):
    /// a wrong-signed ceiling is refused before any motion
    /// ([`PickDepth::ceiling_is_valid`]).
    pub deepest_safe_steps: Option<i64>,
    /// Vacuum settle time after opening the valve before the switch is
    /// believed. Default 300 ms.
    pub vacuum_settle: Duration,
    /// How long after the settle window the switch may take to assert.
    /// Default 1000 ms.
    pub vacuum_grace: Duration,
    /// Poll interval while waiting on the vacuum switch. Default 50 ms.
    pub vacuum_poll: Duration,
    /// Sign of a downward step: `-1` (default — the 2026-09-12 incident
    /// records `z` pulses *decreasing* as nozzles descended) or `+1` if a jog
    /// test on the machine shows the opposite. Anything else is refused.
    pub descend_sign: i32,
    /// Whether the bottom-camera tip check is required even when vacuum
    /// confirmed the seat. Default `true` when a station is provided.
    pub require_camera: bool,
}

impl Default for PickDepthConfig {
    fn default() -> Self {
        Self {
            step_increment_steps: 10,
            max_descent_steps: 2000,
            deepest_safe_steps: None,
            vacuum_settle: Duration::from_millis(300),
            vacuum_grace: Duration::from_millis(1000),
            vacuum_poll: Duration::from_millis(50),
            descend_sign: -1,
            require_camera: true,
        }
    }
}

/// The vacuum seam for a teach: the contract evaluator, the probe, and the
/// clock/sleep the poll loop needs. `None` when no vacuum reading is
/// available — the teach then runs on the bottom-camera tip check alone.
pub struct VacuumSeam<'a> {
    /// The shared-switch evaluator (pure contract logic).
    pub switch: &'a VacuumSwitch,
    /// The live switch reading.
    pub probe: &'a mut dyn VacuumProbe,
    /// Monotonic clock, nanoseconds.
    pub now_ns: &'a dyn Fn() -> u64,
    /// Sleep (real on the host, no-op in tests).
    pub sleep: &'a dyn Fn(Duration),
}

/// Everything one pick-depth teach needs.
pub struct PickDepthTeach<'a> {
    /// The router (gantry jogs).
    pub router: &'a MachineRouter,
    /// The Z axis for this head (soft limits + telemetry settle).
    pub axis: &'a mut dyn StepFocusAxis,
    /// The top-camera pick-point measurer (pocket check).
    pub measurer: &'a mut dyn PositionMeasurer,
    /// The bottom-camera tip checker.
    pub tip: &'a mut dyn TipChecker,
    /// The head-valve control (vacuum open/close for this head).
    pub valves: &'a mut dyn ValveControl,
    /// The vacuum seam, when a reading is available.
    pub vacuum: Option<VacuumSeam<'a>>,
    /// The head position 1..=12 (the Z lift that descends).
    pub head: NozzleIndex,
    /// The same head as a contract [`HeadId`] (for the vacuum verdict).
    pub head_id: HeadId,
    /// The feeder slot being taught (table XY + loaded part/package).
    pub feeder: &'a FeederAssignment,
    /// The absolute pick point to teach at: the bank's measured XY when the
    /// feeder is calibrated, else the table XY as-is (the vendor origin is
    /// the machine origin — no frame offset).
    pub pick_point: (f64, f64),
    /// Gantry XY that puts this head's tip over the bottom camera, when the
    /// tip check is to run. Required when there is no vacuum probe, or when
    /// `require_camera` is set. The operator measures it by jogging the tip
    /// to the centre of the bottom-camera frame and recording the gantry
    /// position.
    pub camera_station: Option<(f64, f64)>,
    /// The safe/travel Z the head parks at, motor steps. Operator-set; must
    /// be inside the axis soft limits.
    pub safe_z_steps: i64,
    /// Teach configuration.
    pub config: &'a PickDepthConfig,
    /// Unix time in milliseconds, for the record.
    pub now_unix_ms: i64,
}

/// What a successful teach returns.
#[derive(Debug, Clone, PartialEq)]
pub struct PickDepthOutcome {
    /// The taught depth (the caller records it in the bank).
    pub depth: PickDepth,
    /// How the pick was verified.
    pub verified_by: PickVerification,
    /// `true` when the vacuum switch confirmed the seat.
    pub vacuum_verified: bool,
    /// `true` when the bottom-camera tip check confirmed the part.
    pub camera_verified: bool,
}

/// Teach one (feeder, head) pick depth.
///
/// The returned [`PickDepth`] is **not** stored by this function — the caller
/// records it in the bank, so a failed teach (or a crash between teach and
/// record) never leaves a half-taught depth behind.
///
/// On every exit the vacuum valve is closed (when opened) and the head is
/// retracted to the safe height. A part stays on the nozzle after a
/// successful teach; the operator clears it — there is no reject station yet.
///
/// # Errors
/// Any refusal, with an operator-facing message: empty pocket, no
/// verification path, no grip at any depth up to the bound, contradictory
/// vacuum/camera evidence, a soft-limit violation, or a link failure. On
/// error nothing is recorded.
pub fn teach_pick_depth(mut teach: PickDepthTeach<'_>) -> Result<PickDepthOutcome, String> {
    let feeder_no = u8::try_from(teach.feeder.index)
        .map_err(|_| format!("feeder index {} is not a feeder number", teach.feeder.index))?;
    if teach.feeder.part.is_none() {
        return Err(format!("feeder {feeder_no} has no part loaded — cannot teach an empty slot"));
    }
    if teach.feeder.package.is_none() {
        return Err(format!(
            "feeder {feeder_no} has no package loaded — cannot teach an empty slot"
        ));
    }
    if teach.config.step_increment_steps <= 0 {
        return Err("pick-depth step increment must be > 0".to_owned());
    }
    if teach.config.max_descent_steps <= 0 {
        return Err("pick-depth max descent must be > 0".to_owned());
    }
    if teach.config.descend_sign != 1 && teach.config.descend_sign != -1 {
        return Err("pick-depth descend sign must be +1 or -1".to_owned());
    }
    // Fail fast on a wrong-signed ceiling, BEFORE any motion: a positive
    // ceiling with descend_sign -1 is an operator error (a forgotten minus
    // in --deepest-safe-z-steps, or a focus_z_steps value pasted as a
    // ceiling), not a value to clamp or proceed with. The teach refuses
    // here rather than probing toward an inverted bound.
    if let Some(ceiling) = teach.config.deepest_safe_steps {
        if !PickDepth::ceiling_is_valid(ceiling, teach.config.descend_sign) {
            return Err(format!(
                "deepest safe Z {ceiling} steps has the wrong sign for descend_sign {} — descent is negative on this machine, so the ceiling must be <= 0 (did you forget the minus in --deepest-safe-z-steps?); refusing before any motion",
                teach.config.descend_sign
            ));
        }
    }
    let (soft_min, soft_max) = teach.axis.soft_limits_steps();
    if teach.safe_z_steps < soft_min || teach.safe_z_steps > soft_max {
        return Err(format!(
            "safe Z {} steps is outside the soft limits [{soft_min}, {soft_max}]",
            teach.safe_z_steps
        ));
    }
    let needs_camera = teach.vacuum.is_none() || teach.config.require_camera;
    if needs_camera && teach.camera_station.is_none() {
        return Err(
            "no bottom-camera station given, and the tip check is required (no vacuum probe, or require_camera) — measure the station first"
                .to_owned(),
        );
    }

    let mut seam = teach.vacuum.take();
    let mut vacuum_opened = false;

    let inner = teach_inner(&mut teach, feeder_no, &mut seam, &mut vacuum_opened);

    // Cleanup on every exit: close the valve, retract the head. A cleanup
    // failure is reported, never swallowed — but it must not mask the teach's
    // own result.
    let mut cleanup_notes: Vec<String> = Vec::new();
    if vacuum_opened {
        let valve = HeadValve::new(ValveBankId::Vacuum, teach.head);
        if let Err(e) = teach.valves.set_valve(valve, ValveSignal::CLOSED) {
            cleanup_notes.push(format!("vacuum valve failed to close: {e}"));
        }
    }
    if let Err(e) = teach.axis.move_to_step_and_settle(teach.safe_z_steps) {
        cleanup_notes.push(format!("head failed to retract to safe Z: {e}"));
    }

    match inner {
        Ok((pick_z_steps, verified_by, vacuum_verified, camera_verified)) => {
            if !cleanup_notes.is_empty() {
                return Err(format!(
                    "pick depth {pick_z_steps} steps was measured but cleanup failed ({}) — depth NOT recorded, inspect the machine",
                    cleanup_notes.join("; ")
                ));
            }
            // The ceiling is the operator's when given; otherwise the taught
            // depth itself — nothing may ever descend deeper than the
            // measured grip point.
            let deepest_safe_steps = teach.config.deepest_safe_steps.unwrap_or(pick_z_steps);
            Ok(PickDepthOutcome {
                depth: PickDepth::TaughtSteps {
                    baseline_steps: pick_z_steps,
                    deepest_safe_steps,
                    per_head_trim_steps: Default::default(),
                    vacuum_verified,
                },
                verified_by,
                vacuum_verified,
                camera_verified,
            })
        }
        Err(e) => {
            if cleanup_notes.is_empty() {
                Err(e)
            } else {
                Err(format!("{e}; cleanup also failed: {}", cleanup_notes.join("; ")))
            }
        }
    }
}

/// The teach itself: park, pocket-check, descend-and-probe. The caller owns
/// cleanup. Returns (pick depth, verification, vacuum?, camera?).
fn teach_inner(
    teach: &mut PickDepthTeach<'_>,
    feeder_no: u8,
    seam: &mut Option<VacuumSeam<'_>>,
    vacuum_opened: &mut bool,
) -> Result<(i64, PickVerification, bool, bool), String> {
    let config = teach.config;
    let (soft_min, soft_max) = teach.axis.soft_limits_steps();

    // Park at the safe height first: no gantry move with a nozzle down.
    teach.axis.move_to_step_and_settle(teach.safe_z_steps)?;

    // Move the gantry to the pick point: the bank's measured XY when the
    // feeder is calibrated, else the table XY as-is — the vendor origin is
    // the machine origin, there is no frame offset.
    let (pick_x, pick_y) = teach.pick_point;
    move_gantry_to(teach.router, pick_x, pick_y)?;

    // Pocket check: a part must be present at the pick point. A successful
    // measurement proves it; an error is a refusal, not an empty pocket to
    // teach on.
    teach.measurer.measure_pick_point(feeder_no, pick_x, pick_y).map_err(|e| {
        format!("feeder {feeder_no} pocket check failed: {e} — no part at the pick point, nothing taught")
    })?;

    // Descend in small steps. The candidate depth is bounded by the soft
    // limits, by max_descent below the safe height, and by the operator's
    // hard ceiling — whichever comes first. The ceiling uses the ONE shared
    // check (PickDepth::z_step_within_ceiling, same as the gate): a candidate
    // outside the safe interval ends the search. It is two-sided, so a sign
    // error ends the teach instead of probing past the ceiling.
    let mut depth: Option<i64> = None;
    let mut vacuum_verified = false;
    let mut camera_verified = false;
    let mut k: i64 = 1;
    loop {
        let candidate =
            teach.safe_z_steps + i64::from(config.descend_sign) * k * config.step_increment_steps;
        if candidate < soft_min || candidate > soft_max {
            break;
        }
        if (candidate - teach.safe_z_steps).abs() > config.max_descent_steps {
            break;
        }
        if let Some(ceiling) = config.deepest_safe_steps {
            if !PickDepth::z_step_within_ceiling(candidate, ceiling, config.descend_sign) {
                break;
            }
        }
        teach.axis.move_to_step_and_settle(candidate)?;

        if let Some(s) = seam {
            // Open the valve with the nozzle at the candidate: the contract's
            // settle/grace clock runs from valve-open, which is now the touch
            // time — not the start of the descent.
            let valve = HeadValve::new(ValveBankId::Vacuum, teach.head);
            teach.valves.set_valve(valve, ValveSignal::OPEN).map_err(|e| e.to_string())?;
            *vacuum_opened = true;
            let vacuum_on_ns = (s.now_ns)();
            match poll_vacuum(s, teach.head_id, vacuum_on_ns, config)? {
                PollOutcome::Seated => {
                    depth = Some(candidate);
                    vacuum_verified = true;
                    break;
                }
                PollOutcome::NotSeated => {
                    // No grip at this depth: close the valve (no vacuum drag
                    // on the next approach) and descend further.
                    let valve = HeadValve::new(ValveBankId::Vacuum, teach.head);
                    teach
                        .valves
                        .set_valve(valve, ValveSignal::CLOSED)
                        .map_err(|e| e.to_string())?;
                    *vacuum_opened = false;
                }
            }
        } else {
            // No vacuum probe: retract, check the tip at the camera station.
            teach.axis.move_to_step_and_settle(teach.safe_z_steps)?;
            let (sx, sy) = teach.camera_station.ok_or_else(|| {
                "no bottom-camera station given for the camera-only teach".to_owned()
            })?;
            move_gantry_to(teach.router, sx, sy)?;
            if teach.tip.part_on_tip(teach.head.get())? {
                depth = Some(candidate);
                camera_verified = true;
                break;
            }
            // No part on the tip: back to the feeder for the next candidate.
            // (If the part was knocked off the tape instead of gripped, the
            // deeper candidates will not grip either, and the teach refuses
            // at the bound with "inspect the feeder".)
            move_gantry_to(teach.router, pick_x, pick_y)?;
        }
        k += 1;
    }

    let pick_z_steps = depth.ok_or_else(|| {
        format!(
            "feeder {feeder_no} head {}: no pick at any depth within the soft limits [{soft_min}, {soft_max}] and max descent {} steps — inspect the feeder and the nozzle; nothing recorded",
            teach.head.get(),
            config.max_descent_steps
        )
    })?;

    // With vacuum, the tip check confirms the seat when required (and when a
    // station is provided). Contradictory evidence refuses: a seated switch
    // with no part on the tip means something is wrong with the verification,
    // not with the pick — do not record a depth on it.
    if vacuum_verified && config.require_camera {
        if let Some((sx, sy)) = teach.camera_station {
            teach.axis.move_to_step_and_settle(teach.safe_z_steps)?;
            move_gantry_to(teach.router, sx, sy)?;
            if teach.tip.part_on_tip(teach.head.get())? {
                camera_verified = true;
            } else {
                return Err(format!(
                    "feeder {feeder_no} head {}: vacuum confirmed a seat at {pick_z_steps} steps but no part is on the tip — contradictory evidence, inspect the nozzle and the bottom camera; nothing recorded",
                    teach.head.get()
                ));
            }
        }
    }

    let verified_by = match (vacuum_verified, camera_verified) {
        (true, true) => PickVerification::VacuumAndCamera,
        (true, false) => PickVerification::Vacuum,
        (false, true) => PickVerification::Camera,
        (false, false) => {
            return Err(
                "pick depth found but neither vacuum nor camera verified it — refusing to record"
                    .to_owned(),
            );
        }
    };
    Ok((pick_z_steps, verified_by, vacuum_verified, camera_verified))
}

/// The outcome of one vacuum poll at one candidate depth.
enum PollOutcome {
    /// The switch confirmed the seat at this depth.
    Seated,
    /// The switch did not confirm within settle + grace at this depth.
    NotSeated,
}

/// Poll the vacuum switch at one candidate depth until the verdict is known:
/// `SeatedConfirmed` ends the search, `NotSeated` (after settle + grace)
/// means descend further. `Nominal` keeps polling within the grace window.
///
/// # Errors
/// The probe failed, or the switch tripped (handed up with its code — the
/// fault engine, not this routine, decides severity).
fn poll_vacuum(
    seam: &mut VacuumSeam<'_>,
    head_id: HeadId,
    vacuum_on_ns: u64,
    config: &PickDepthConfig,
) -> Result<PollOutcome, String> {
    let switch = seam.switch;
    let settle = DurationNs::from_millis(
        u64::try_from(config.vacuum_settle.as_millis()).unwrap_or(u64::MAX),
    );
    let grace =
        DurationNs::from_millis(u64::try_from(config.vacuum_grace.as_millis()).unwrap_or(u64::MAX));
    let vacuum_on_at = TimePoint::from_nanos(vacuum_on_ns);
    let deadline_ns = vacuum_on_ns.saturating_add(settle.0).saturating_add(grace.0);
    loop {
        let now_ns = (seam.now_ns)();
        let reading = VacuumSwitchReading {
            asserted: seam.probe.vacuum_asserted(head_id.0)?,
            received_at: TimePoint::from_nanos(now_ns),
            cycle: CycleStamp(0),
        };
        // Within the settle window the switch is not yet believed; after it,
        // the part must prove seated.
        let phase = if now_ns.saturating_sub(vacuum_on_ns) < settle.0 {
            PickPhase::Settling { vacuum_on_at, settle }
        } else {
            PickPhase::Verifying { vacuum_on_at }
        };
        match switch.evaluate(phase, PickBreadth::SingleHead(head_id), &reading) {
            SwitchVerdict::SeatedConfirmed { .. } => return Ok(PollOutcome::Seated),
            SwitchVerdict::NotSeated { .. } => return Ok(PollOutcome::NotSeated),
            SwitchVerdict::Nominal => {
                if now_ns >= deadline_ns {
                    // Grace exhausted without a verdict: treat as not seated
                    // at this depth rather than waiting forever.
                    return Ok(PollOutcome::NotSeated);
                }
                (seam.sleep)(config.vacuum_poll);
            }
            SwitchVerdict::Trip { code, detail } => {
                return Err(format!("vacuum switch tripped ({code:?}): {detail}"));
            }
            // Unreachable at single-head breadth, but refuse rather than
            // treating a manifold verdict as a per-part claim.
            other => {
                return Err(format!(
                    "vacuum switch returned a manifold verdict ({other:?}) for a single-head pick — refusing"
                ));
            }
        }
    }
}
