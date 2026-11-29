//! Router adapters: absolute gantry positioning and the Z focus axis over a
//! [`MachineRouter`].
//!
//! These are thin — the router owns the topology routing and the link, the
//! adapters only add the bounds and the absolute-position bookkeeping the
//! teach routines need.

use std::time::Duration;

use smt_link::topology::MachineRouter;
use smt_link::udp::{HeadMode, HeadValve, NozzleIndex, ValveSignal};
use smt_vision::frame::StepFocusAxis;

use crate::measurer::ValveControl;

/// Move the gantry to an absolute machine XY (`x_mm`, `y_mm`).
///
/// Reads the current position from the motion controller, computes the
/// relative jog, and sends it through the router (topology-routed: ZMC303X in
/// the fitted topology, never `:1000`). A zero delta sends nothing.
///
/// # Errors
/// No position feedback (legacy topology), or the jog itself failed.
pub fn move_gantry_to(
    router: &MachineRouter,
    x_mm: f64,
    y_mm: f64,
) -> Result<(), String> {
    let (cx, cy) = router.gantry_position_mm().map_err(|e| e.to_string())?;
    let dx = x_mm - cx;
    let dy = y_mm - cy;
    if dx.abs() < 1e-9 && dy.abs() < 1e-9 {
        return Ok(());
    }
    router.jog_xy_mm(dx, dy).map_err(|e| e.to_string())
}

/// A [`StepFocusAxis`] over a [`MachineRouter`]: Z motion on the head board
/// (`:2000`) for one nozzle, with operator-supplied soft limits.
///
/// # ⚠ No invented limits
///
/// The head board enforces no travel limit, so the limits are constructor
/// parameters with **no default** — the operator sets them from the machine's
/// measured safe Z envelope (park the nozzle at its top and bottom travel,
/// read the `z,<pulses>,s` telemetry). Every target is bounds-checked against
/// them here *and* by the teach routines before it is sent.
///
/// # ⚠ Code00 is assumed absolute — and the adapter checks that assumption
///
/// The head grammar's codes `00` and `10` are both in use, and relative vs
/// absolute is **not established** in the repo. This adapter sends `Code00`
/// and then waits for the `z,<pulses>,s` telemetry to reach the absolute
/// target: if `Code00` were relative, the telemetry would never reach the
/// target and the wait times out rather than the nozzle moving wrongly.
/// A timeout is a refusal, not a position.
pub struct RouterStepAxis<'a> {
    /// The router (owns the link and the topology routing).
    router: &'a MachineRouter,
    /// The nozzle whose Z lift this axis drives.
    nozzle: NozzleIndex,
    /// Soft-limit low bound, motor steps (inclusive).
    min_steps: i64,
    /// Soft-limit high bound, motor steps (inclusive).
    max_steps: i64,
    /// Backlash compensation margin, motor steps.
    backlash_margin_steps: i64,
    /// Settle tolerance for the telemetry wait, motor steps.
    settle_tol_steps: i64,
    /// How long to wait for the telemetry to settle, at most.
    settle_timeout: Duration,
}

impl<'a> RouterStepAxis<'a> {
    /// Build an axis adapter. `min_steps` must be ≤ `max_steps`.
    ///
    /// # Errors
    /// `min_steps > max_steps`, or a negative margin / tolerance / timeout.
    pub fn new(
        router: &'a MachineRouter,
        nozzle: NozzleIndex,
        min_steps: i64,
        max_steps: i64,
        backlash_margin_steps: i64,
        settle_tol_steps: i64,
        settle_timeout: Duration,
    ) -> Result<Self, String> {
        if min_steps > max_steps {
            return Err(format!(
                "Z soft limits inverted: min {min_steps} > max {max_steps}"
            ));
        }
        if backlash_margin_steps < 0 || settle_tol_steps < 0 {
            return Err("backlash margin and settle tolerance must be >= 0".to_owned());
        }
        Ok(Self {
            router,
            nozzle,
            min_steps,
            max_steps,
            backlash_margin_steps,
            settle_tol_steps,
            settle_timeout,
        })
    }

    /// The nozzle this axis drives.
    #[must_use]
    pub fn nozzle(&self) -> NozzleIndex {
        self.nozzle
    }
}

impl StepFocusAxis for RouterStepAxis<'_> {
    fn soft_limits_steps(&self) -> (i64, i64) {
        (self.min_steps, self.max_steps)
    }

    fn backlash_margin_steps(&self) -> i64 {
        self.backlash_margin_steps
    }

    fn move_to_step_and_settle(&mut self, target_step: i64) -> Result<(), String> {
        let (min, max) = self.soft_limits_steps();
        if target_step < min || target_step > max {
            return Err(format!(
                "Z target {target_step} steps outside soft limits [{min}, {max}] — refused, nozzle not moved"
            ));
        }
        self.router
            .head_lift_steps(HeadMode::Code00, self.nozzle, target_step)
            .map_err(|e| e.to_string())?;
        // Self-checking: if Code00 were relative, the telemetry never reaches
        // the absolute target and this times out instead of moving wrongly.
        self.router
            .wait_z_telemetry_settled(target_step, self.settle_tol_steps, self.settle_timeout)
            .map(|_| ())
    }

    fn stop_now(&mut self) {
        // No per-nozzle stop datagram is known on the head board; the honest
        // best effort is the full software stop fan-out. The physical E-stop
        // remains the only stop independent of host/link liveness.
        let _ = self.router.stop_all();
    }
}

/// Valve control over a [`MachineRouter`]: one head valve on `:2000`.
pub struct RouterValves<'a> {
    /// The router (owns the link and the topology routing).
    router: &'a MachineRouter,
}

impl<'a> RouterValves<'a> {
    /// Build valve control over a router.
    #[must_use]
    pub fn new(router: &'a MachineRouter) -> Self {
        Self { router }
    }
}

impl ValveControl for RouterValves<'_> {
    fn set_valve(&mut self, valve: HeadValve, signal: ValveSignal) -> Result<(), String> {
        self.router.set_head_valve(valve, signal).map_err(|e| e.to_string())
    }
}
