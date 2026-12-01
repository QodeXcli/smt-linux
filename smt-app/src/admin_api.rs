//! Enterprise Admin Teach & Verify HTTP API for `smt camera-service` (port 8082).
//!
//! # ⚠ Standing safety residuals (non-negotiable per `CLAUDE.md`)
//!
//! * Every motion endpoint requires an active [`AdminTeachSession`] opened after explicit
//!   operator acknowledgement of `SafetyResidual::AS_BUILT` (single-channel E-stop needing
//!   a hand, no EDM, no guard interlock, no STM32 controller-side travel limits).
//! * `POST /api/admin/stop-all` bypasses session locks, cancels [`CancelToken`], fans out
//!   stop across all three controllers (`ZMC303X`, `:1000`, `:2000`), and returns the full
//!   [`StopFanoutReport`] honestly.
//! * Every Z bound in this module is the two-sided check
//!   `deepest_safe_z_steps <= target <= 0` (shared [`PickDepth`] predicates) —
//!   a positive ceiling or a positive target is refused before any motion.
//!   The safe-Z interlock (`102w`) is NOT fire-and-forget: the gantry waits
//!   for the `z<n>` zero markers of the heads that descended since the last
//!   confirmed retract (`dirty_heads` bitmask; a fresh router falls back to
//!   the fitted set 1–8) on `:6666` before any XY move, and a
//!   [`AdminState::z_retracted`] flag skips the round-trip only while the
//!   nozzles are already known up.
//! * Vacuum polarity is **unconfirmed on hardware**: `ValveSignal::OPEN`
//!   (`00<n>k`) / `CLOSED` (`00<n>q`) comes from the vendor IL only — the
//!   1-minute on-host test (audio check `10188k` vs `10188q` on `:1000`
//!   first — pneumatics are active-low, `k` = active, so `10188k` is pump
//!   ON and `10188q` is pump OFF — then `001k` vs `001q` on nozzle 1 with
//!   the pump really on) must close it before the first verify-pick. This
//!   module uses the signal names as the wire convention, never as observed
//!   physics.
//! * Blow is the vendor's full 3-stage sequence (`1022r`, 58 ms gap,
//!   `10<t>Q`, then the per-nozzle pulse) — see
//!   [`MachineRouter::head_blow`](smt_link::topology::MachineRouter::head_blow).
//! * The XY soft limits and the bottom-camera station are operator-supplied
//!   CLI values. Until they are supplied, XY motion (limits) and verify-pick /
//!   trial-place (station) refuse outright rather than moving on a guessed
//!   coordinate.
//! * The Z settle wait assumes the `z,<pulses>,s` telemetry stream follows the
//!   axis that just moved (see `docs/SAFETY-RESIDUALS.md` 2026-11-30). A
//!   timeout fails safe: the move is refused.
//!
//! # Transport
//!
//! These handlers are transport-agnostic: `camera_service.rs` parses the HTTP
//! request, calls them from a blocking task, and serialises the result. Nothing
//! here knows about sockets.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use smt_calibration::bank_store::BankStore;
use smt_calibration::RouterStepAxis;
use smt_contract::feeder_bank::{FeederBank, FeederCalibration, FeederSlotState, PickDepth};
use smt_contract::pneumatic::HeadId;
use smt_contract::time::TimePoint;
use smt_link::topology::{MachineRouter, StopFanoutReport};
use smt_link::udp::{HeadMode, HeadValve, NozzleIndex, ValveBankId, ValveSignal};
use smt_planner::fiducial::{
    align as align_fiducials, Alignment, AlignmentBounds, Fiducial, ScalePolicy,
};
use smt_vision::admin_store::{
    load_camera_affine_calibration, load_top_nozzle_offset, resolve_placement_settings,
    save_camera_affine_calibration, save_placement_settings, save_top_nozzle_offset,
    CameraAffineCalibration, OffsetMethod, PlacementSettings, TopCamNozzleOffset,
};
use smt_vision::autofocus::{run_autofocus, AutofocusConfig};
use smt_vision::camera::CameraId;
use smt_vision::frame::{CancelToken, GrayFrame, PixelCamera, StepFocusAxis};
use smt_vision::matcher::MatchOutcome;
use smt_vision::nine_point::{fit_and_accept, AffineFit, CalibrationSample};
use smt_vision::settings::{camera_db_key, CameraSettings};
use smt_vision::subpixel::{align_chip_subpixel, detect_fiducial_subpixel};
use smt_vision::top_nozzle_cal::{
    build_pad_verify_overlay, click_to_center_gantry_delta, compute_feeder_nudge,
    nozzle_to_top_cam_gantry_xy, solve_stamp_offset, top_cam_to_nozzle_gantry_xy, CameraMounting,
};

/// Z telemetry settle tolerance (steps) for retract / pick / place confirmation.
const Z_SETTLE_TOL_STEPS: i64 = 5;
/// Z telemetry settle timeout for retract / pick / place confirmation.
const Z_SETTLE_TIMEOUT: Duration = Duration::from_secs(5);
/// Timeout for the `102w` retract confirmation: the required heads (dirty
/// set; the fitted set 1–8 when none descended yet) must report their `z<n>`
/// zero marker inside this window, or the XY move refuses.
const Z_ZERO_TIMEOUT: Duration = Duration::from_secs(10);
/// Default hover clearance above the taught pick depth, in motor steps.
/// A UI default in steps, not a measured machine fact (the Z scale in
/// pulses/mm is unvalidated; at the claimed 100 pulses/mm this is ~2 mm).
const DEFAULT_HOVER_CLEARANCE_STEPS: i64 = 200;

/// Active operator teach session with inactivity deadman timeout.
#[derive(Debug, Clone)]
pub struct AdminTeachSession {
    /// Named operator (written to every SQLite audit row).
    pub operator_id: String,
    /// When the session was last touched.
    pub last_activity: Instant,
    /// Maximum idle time before automatic disarm.
    pub idle_ttl: Duration,
}

impl AdminTeachSession {
    /// Whether the session is still valid at `now`.
    #[must_use]
    pub fn is_alive(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.last_activity) <= self.idle_ttl
    }
}

/// Shared state behind the `/api/admin/*` routes.
pub struct AdminState {
    /// Active three-controller hardware router (`ZMC303X` + `:1000` + `:2000`).
    pub router: Arc<MachineRouter>,
    /// Shared software cancellation token.
    pub cancel: CancelToken,
    /// Live feeder calibration bank (backed by SQLite v2/v3).
    pub feeders: Mutex<FeederBank>,
    /// The SQLite store behind [`AdminState::feeders`]: every in-memory bank
    /// mutation is persisted back through it, so the store stays authoritative.
    pub bank_store: Mutex<BankStore>,
    /// Active SQLite connection for v3 tables.
    pub db: Mutex<Connection>,
    /// Active operator teach session (`None` = motion refused).
    pub session: Mutex<Option<AdminTeachSession>>,
    /// Validated `TopMark` 9-point affine calibration (`None` = click-to-center / pad verify refused).
    pub top_affine: Mutex<Option<(AffineFit, (f64, f64))>>,
    /// Validated `BottomComponent` 9-point affine calibration.
    pub bottom_affine: Mutex<Option<(AffineFit, (f64, f64))>>,
    /// Current tracked gantry position `(x_mm, y_mm)`.
    pub gantry_xy_mm: Mutex<(f64, f64)>,
    /// Whether all Z axes are known to be at zero (retracted). `false` at
    /// startup (unknown) and after any Z descend; set `true` only by a
    /// `102w` retract confirmed with the required heads' `z<n>` markers
    /// (dirty set; fitted set when none descended yet)
    /// ([`AdminState::ensure_z_retracted`]). A single-nozzle lift back to 0
    /// never sets it — it proves one axis, not twelve. When `true`,
    /// [`AdminState::safe_move_gantry_to`] skips the `102w` round-trip, so
    /// micro-jogs and Click-to-Center on already-up nozzles do not re-home
    /// the Z sensors on every click.
    pub z_retracted: Mutex<bool>,
    /// Current active board fiducial alignment.
    pub active_board_alignment: Mutex<Option<Alignment>>,
    /// Machine XY workspace soft limits, when configured (`--x-min/--x-max/--y-min/--y-max`).
    /// `None` refuses all XY motion — no default envelope is invented.
    pub xy_limits_mm: Option<((f64, f64), (f64, f64))>,
    /// Gantry XY where a nozzle sits over the `BottomComponent` camera, when taught
    /// (`--bottom-cam-x/--bottom-cam-y`, or the Studio's "set camera centre" at
    /// runtime — the runtime value applies until restart; the CLI flags are the
    /// durable source). `None` refuses verify-pick and trial-place. The station is
    /// used verbatim for the nozzle being taught, exactly as verify-pick and
    /// trial-place use it: teach it with the nozzle you focus.
    pub bottom_cam_center_xy_mm: Mutex<Option<(f64, f64)>>,
    /// Hard upper bound on a single feeder auto-nudge (e.g. `0.50` mm).
    pub max_single_nudge_mm: f64,
}

// ----------------------------------------------------------------------------
// Request / Response DTOs
// ----------------------------------------------------------------------------

/// `POST /api/admin/session/arm`
#[derive(Debug, Deserialize)]
pub struct ArmSessionReq {
    /// Operator name or badge ID.
    pub operator_id: String,
    /// Must be `true` — operator explicitly acknowledged `SafetyResidual::AS_BUILT`.
    pub acknowledged_safety_residuals: bool,
}

/// `POST /api/admin/jog`
#[derive(Debug, Deserialize)]
pub struct JogReq {
    /// `"x"`, `"y"`, `"z"`, or `"r"`.
    pub axis: String,
    /// Relative millimetres for `x`/`y`, or relative motor steps for `z`/`r`.
    pub delta: f64,
    /// Required for `z` and `r`: 1-based head index (`1..=12`).
    pub head_id: Option<u8>,
    /// Required for `z`: deepest safe Z bound (`<= 0`, negative steps).
    pub deepest_safe_z_steps: Option<i64>,
    /// Current known Z step for bounds check before issuing relative Z step.
    /// ⚠ Operator-supplied (the browser tracks it); the service has no
    /// encoder read behind this value.
    pub current_z_steps: Option<i64>,
}

/// `POST /api/admin/click-center`
#[derive(Debug, Deserialize)]
pub struct ClickCenterReq {
    /// Clicked pixel X in raw `TopMark` coordinates.
    pub pixel_u: f64,
    /// Clicked pixel Y in raw `TopMark` coordinates.
    pub pixel_v: f64,
}

/// `POST /api/admin/nozzle/{head}/stamp-calibrate`
#[derive(Debug, Deserialize)]
pub struct StampCalibrateReq {
    /// 1-based head index (`1..=12`).
    pub head_id: u8,
    /// Gantry XY where nozzle `head_id` stamped the dot.
    pub stamp_gantry_xy_mm: (f64, f64),
    /// Gantry XY where `TopMark` is currently viewing the dot.
    pub view_gantry_xy_mm: (f64, f64),
    /// Expected dot radius in pixels (for `detect_fiducial_subpixel`), or manual click override.
    pub manual_click_px: Option<(f64, f64)>,
    /// Expected stamp radius in pixels when auto-detecting.
    pub expected_radius_px: Option<f64>,
}

/// `POST /api/admin/feeder/{slot}/dry-hover`
#[derive(Debug, Deserialize)]
pub struct DryHoverReq {
    /// 1-based head index (`1..=12`) whose nozzle hovers over the pocket.
    pub head_id: u8,
    /// Hover clearance above the taught pick depth, in motor steps toward
    /// zero (`None` = [`DEFAULT_HOVER_CLEARANCE_STEPS`]).
    pub clearance_steps: Option<i64>,
}

/// Response for `POST /api/admin/feeder/{slot}/dry-hover`.
#[derive(Debug, Serialize)]
pub struct DryHoverResp {
    /// Gantry XY the nozzle was parked at (pocket XY shifted by the
    /// validated `TopMark` ↔ Nozzle offset).
    pub gantry_xy_mm: (f64, f64),
    /// Where the hover point came from: `"measured"` (taught pick XY) or
    /// `"table_seed"` (job-table seed, camera look only).
    pub source: &'static str,
    /// Applied hover height in motor steps (`<= 0`; `0` = stayed at safe Z).
    /// A measured slot hovers at `baseline_z_steps + clearance_steps`,
    /// clamped to `<= 0`; a seed slot never descends.
    pub hover_z_steps: i64,
    /// Whether the requested hover height was clamped to `<= 0` (clearance
    /// exceeded the taught depth — the nozzle stayed at safe Z instead of
    /// being driven to a positive step).
    pub hover_z_clamped: bool,
}

/// `POST /api/admin/part/release`
#[derive(Debug, Deserialize)]
pub struct PartReleaseReq {
    /// 1-based head index (`1..=12`) holding the part.
    pub head_id: u8,
    /// Operator-chosen park point to drop the part over (e.g. above a tray
    /// or bin). `None` releases in place, at the current gantry position.
    pub park_xy_mm: Option<(f64, f64)>,
}

/// Response for `POST /api/admin/part/release`.
#[derive(Debug, Serialize)]
pub struct PartReleaseResp {
    /// Gantry XY the part was released over.
    pub released_over_xy_mm: (f64, f64),
    /// Whether the gantry moved to a park point (`false` = released in place).
    pub moved_to_park: bool,
}

/// `POST /api/admin/feeder/{slot}/verify-pick`
#[derive(Debug, Deserialize)]
pub struct VerifyPickReq {
    /// 1-based head index (`1..=12`).
    pub head_id: u8,
    /// Expected part label on that slot (verified against `FeederBank::admits`).
    pub expected_part: String,
}

/// Response for `POST /api/admin/feeder/{slot}/verify-pick`.
#[derive(Debug, Serialize)]
pub struct VerifyPickResp {
    /// Part offset on the nozzle, micrometres (+ = right in image frame).
    pub dx_um: f64,
    /// Part offset on the nozzle, micrometres (+ = down in image frame).
    pub dy_um: f64,
    /// Part angle on the nozzle, degrees.
    pub angle_deg: f64,
}

/// `POST /api/admin/feeder/{slot}/nudge`
#[derive(Debug, Deserialize)]
pub struct FeederNudgeReq {
    /// Measured part offset on `BottomComponent` in micrometres `(dx_um, dy_um)`.
    pub bottom_offset_um: (f64, f64),
    /// Nozzle rotation at pick, degrees.
    pub pick_angle_deg: f64,
    /// Nozzle rotation at bottom inspection, degrees.
    pub inspect_angle_deg: f64,
}

/// One board fiducial mark for [`BoardFiducialAlignReq`]: nominal machine XY
/// and the measured machine XY (`None` = not yet measured — the mark is
/// skipped in the fit, never guessed).
pub type FiducialMark = ((f64, f64), Option<(f64, f64)>);

/// `POST /api/admin/board/fiducials/align`
#[derive(Debug, Deserialize)]
pub struct BoardFiducialAlignReq {
    /// Board / job identifier.
    pub board_id: String,
    /// Nominal and measured fiducial points `(nominal_xy, measured_xy)`.
    pub marks: Vec<FiducialMark>,
    /// Maximum allowed board rotation, degrees (e.g. `2.0`).
    pub max_rotation_deg: f64,
    /// Maximum allowed translation, mm (e.g. `5.0`).
    pub max_translation_mm: f64,
    /// Maximum accepted residual at marks, micrometres (e.g. `35.0`).
    pub max_residual_um: f64,
}

/// `POST /api/admin/place/verify-pad`
#[derive(Debug, Deserialize)]
pub struct VerifyPadReq {
    /// Component designator (`"U4"`, `"R1"`).
    pub refdes: String,
    /// Package name (`"0402"`, `"QFN20"`).
    pub package: String,
    /// Board-relative CAD X (already composed with panel origin), mm.
    pub place_x_mm: f64,
    /// Board-relative CAD Y (already composed with panel origin), mm.
    pub place_y_mm: f64,
    /// Programmed placement angle, degrees.
    pub rotation_deg: f64,
    /// Nominal component width (for live pad overlay), mm.
    pub part_width_mm: f64,
    /// Nominal component height (for live pad overlay), mm.
    pub part_height_mm: f64,
}

/// Response for `POST /api/admin/place/verify-pad`.
#[derive(Debug, Serialize)]
pub struct VerifyPadResp {
    /// Target machine XY where `TopMark` was parked.
    pub target_machine_xy_mm: (f64, f64),
    /// Total placement angle (CAD + board fiducial rotation + trim), degrees.
    pub total_angle_deg: f64,
    /// Overlay box in `TopMark` raw pixels for the UI canvas.
    pub overlay_center_px: (f64, f64),
    /// Overlay width, pixels.
    pub overlay_width_px: f64,
    /// Overlay height, pixels.
    pub overlay_height_px: f64,
    /// Overlay angle in image frame, degrees.
    pub overlay_angle_deg: f64,
}

/// `POST /api/admin/place/trial-place` (`试贴`)
#[derive(Debug, Deserialize)]
pub struct TrialPlaceReq {
    /// Feeder slot to pick from (`1..=80`).
    pub feeder_slot: u8,
    /// Expected part label on that slot (verified against `FeederBank::admits`).
    pub expected_part: String,
    /// 1-based head index (`1..=12`).
    pub head_id: u8,
    /// Reference designator (`"R1"`).
    pub refdes: String,
    /// Package (`"0402"`).
    pub package: String,
    /// Head-specific Z trim in steps.
    pub head_z_trim_steps: i64,
    /// Board-relative CAD pose `(x_mm, y_mm, rotation_deg)`.
    pub cad_pose: (f64, f64, f64),
    /// Move `TopMark` back over the placed component afterwards for post-place inspection.
    pub inspect_after_place: bool,
}

/// `POST /api/admin/camera/{cam}/nine-point` — save a nine-point affine fit
/// (persisted to SQLite and loaded into memory immediately).
///
/// Accepts exactly one of `samples` (nine 9-point samples, fitted here with
/// `fit_and_accept`) or `fit` (a ready-made fit with its worst residual).
#[derive(Debug, Deserialize)]
pub struct NinePointSaveReq {
    /// Optical centre in raw image pixels `(u, v)`.
    pub optical_center_px: (f64, f64),
    /// Acceptance bound in millimetres (worst residual).
    pub bound_mm: f64,
    /// Nine-point run: exactly 9 samples, fitted here with `fit_and_accept`.
    #[serde(default)]
    pub samples: Option<Vec<NinePointSampleDto>>,
    /// Ready-made fit (6 coefficients + worst residual), saved as-is.
    #[serde(default)]
    pub fit: Option<ReadyFitDto>,
}

/// One nine-point sample: machine stop + matched image point.
#[derive(Debug, Deserialize)]
pub struct NinePointSampleDto {
    /// Machine X at this stop, millimetres.
    pub machine_x_mm: f64,
    /// Machine Y at this stop, millimetres.
    pub machine_y_mm: f64,
    /// Where the target matched in the image, pixels (column).
    pub pixel_u: f64,
    /// Where the target matched in the image, pixels (row).
    pub pixel_v: f64,
}

/// A ready-made affine fit with its worst residual.
#[derive(Debug, Deserialize)]
pub struct ReadyFitDto {
    /// ∂x/∂u, millimetres per pixel.
    pub a: f64,
    /// ∂x/∂v, millimetres per pixel.
    pub b: f64,
    /// X translation, millimetres.
    pub c: f64,
    /// ∂y/∂u, millimetres per pixel.
    pub d: f64,
    /// ∂y/∂v, millimetres per pixel.
    pub e: f64,
    /// Y translation, millimetres.
    pub f: f64,
    /// Worst residual of this fit, millimetres.
    pub max_residual_mm: f64,
}

/// `POST /api/calibration/move-to-bottom-cam` — move the gantry so the selected
/// nozzle sits over the `BottomComponent` camera.
#[derive(Debug, Deserialize)]
pub struct MoveToBottomCamReq {
    /// 1-based head index (`1..=12`).
    pub nozzle: u8,
}

/// `POST /api/calibration/set-cam-center` — record the gantry XY where a nozzle
/// sits over the `BottomComponent` camera (runtime value, applies until restart).
#[derive(Debug, Deserialize)]
pub struct SetCamCenterReq {
    /// Gantry X, millimetres.
    pub x_mm: f64,
    /// Gantry Y, millimetres.
    pub y_mm: f64,
}

/// `POST /api/camera/{cam}/autofocus` — Tenengrad sweep for one nozzle.
///
/// The sweep range is validated against the stored placement ceiling
/// (`deepest_safe_z_steps`): the sweep never goes below it, and the endpoint
/// refuses outright when no placement settings are saved.
#[derive(Debug, Deserialize)]
pub struct AutofocusReq {
    /// 1-based head index (`1..=12`).
    pub nozzle: u8,
    /// Sweep start, motor steps (must be `>= deepest_safe_z_steps`).
    pub z_min_steps: i64,
    /// Sweep end, motor steps (must be `<= 0` and `> z_min_steps`).
    pub z_max_steps: i64,
    /// Coarse sweep step, motor steps (default 40).
    #[serde(default)]
    pub coarse_step: Option<i64>,
    /// Fine sweep step around the coarse peak, motor steps (default 4).
    #[serde(default)]
    pub fine_step: Option<i64>,
    /// Frames averaged per Z stop (default 3).
    #[serde(default)]
    pub frames_to_average: Option<usize>,
}

/// One nozzle's focus entry in `POST /api/calibration/save`.
#[derive(Debug, Deserialize)]
pub struct CalibrationFocusSave {
    /// Focus Z position in motor steps, axis frame: descent is negative, so a
    /// taught focus is always `< 0`. A positive value is the unvalidated legacy
    /// convention (`600` in the page's static table) and is refused, not stored.
    pub focus_z_steps: i64,
}

/// `POST /api/calibration/save` — persist taught focus positions.
///
/// Only `focus_z_steps` is server state; the page may send its full matrix rows
/// and every other field is ignored (the static columns — tip type, offsets,
/// wobble — are not stored here).
#[derive(Debug, Deserialize)]
pub struct CalibrationSaveReq {
    /// Focus positions by 1-based nozzle number (`"1"` … `"12"`).
    #[serde(default)]
    pub nozzles: std::collections::HashMap<String, CalibrationFocusSave>,
}

/// Response for `POST /api/admin/stop-all`.
#[derive(Debug, Serialize)]
pub struct StopAllResp {
    /// `true` only if all active controllers accepted stop.
    pub all_accepted: bool,
    /// Vendor gantry board (`:1000`) status.
    pub gantry_board_ok: bool,
    /// Vendor head board (`:2000`) status.
    pub head_board_ok: bool,
    /// `ZMC303X` status (`Some(true)` in 3-controller topology).
    pub zmc_ok: Option<bool>,
    /// Any per-controller error details.
    pub errors: Vec<String>,
}

impl From<StopFanoutReport> for StopAllResp {
    fn from(r: StopFanoutReport) -> Self {
        Self {
            all_accepted: r.all_accepted(),
            gantry_board_ok: r.gantry_board_ok,
            head_board_ok: r.head_board_ok,
            zmc_ok: r.zmc_ok,
            errors: r.errors,
        }
    }
}

// ----------------------------------------------------------------------------
// Core Admin Service Handlers (Transport-agnostic: wire directly to Axum / Hyper)
// ----------------------------------------------------------------------------

impl AdminState {
    /// Open an operator teach session after explicit safety residual acknowledgement.
    ///
    /// # Errors
    /// Refuses if `acknowledged_safety_residuals` is `false` or `operator_id` is blank.
    pub fn arm_session(&self, req: &ArmSessionReq) -> Result<(), String> {
        if !req.acknowledged_safety_residuals {
            return Err(
                "refused: operator must explicitly acknowledge standing safety residuals \
                 (single-channel E-stop needing a hand, no EDM, no guard interlock, no STM32 limits)"
                    .to_owned(),
            );
        }
        let op = req.operator_id.trim();
        if op.is_empty() {
            return Err("operator_id is required for audit trail (Axiom A7)".to_owned());
        }
        let mut sess = self.session.lock().map_err(|_| "session lock poisoned".to_owned())?;
        *sess = Some(AdminTeachSession {
            operator_id: op.to_owned(),
            last_activity: Instant::now(),
            idle_ttl: Duration::from_secs(15 * 60),
        });
        Ok(())
    }

    /// Disarm the teach session manually.
    pub fn disarm_session(&self) {
        if let Ok(mut s) = self.session.lock() {
            *s = None;
        }
    }

    /// Unconditional software stop across all controllers — never gated by session state.
    #[must_use]
    pub fn stop_all(&self) -> StopAllResp {
        self.cancel.cancel();
        self.disarm_session();
        StopAllResp::from(self.router.stop_all())
    }

    /// Verify active session, refresh deadman timer, and return `operator_id`.
    fn require_armed_session(&self) -> Result<String, String> {
        if self.cancel.is_cancelled() {
            return Err("machine is in software stop/cancel state; clear and re-arm".to_owned());
        }
        let mut guard = self.session.lock().map_err(|_| "session lock poisoned".to_owned())?;
        let now = Instant::now();
        match guard.as_mut() {
            Some(s) if s.is_alive(now) => {
                s.last_activity = now;
                Ok(s.operator_id.clone())
            }
            Some(_) => {
                *guard = None;
                Err("admin teach session expired (15 min idle deadman); re-arm required".to_owned())
            }
            None => Err("admin teach session is not armed".to_owned()),
        }
    }

    /// Persist one slot's bank state back to SQLite after an in-memory mutation.
    /// The store is the authority; a mutation that lives only in RAM would
    /// silently revert on restart, so a failed write is reported, never swallowed.
    fn persist_slot(&self, slot: &FeederSlotState) -> Result<(), String> {
        let mut store =
            self.bank_store.lock().map_err(|_| "bank store lock poisoned".to_owned())?;
        store.save_slot(slot).map_err(|e| format!("feeder bank store write failed: {e}"))
    }

    /// Record a pick outcome in the bank and persist the slot: a failure counts
    /// toward the 3-strike invalidation, a success resets the streak.
    fn record_pick_result(&self, slot: u8, success: bool) -> Result<(), String> {
        let st = {
            let mut bank = self.feeders.lock().map_err(|_| "feeder lock poisoned".to_owned())?;
            if success {
                bank.note_pick_success(slot);
            } else {
                let _ = bank.note_pick_failure(slot, now_unix_ms());
            }
            bank.get(slot).cloned().ok_or_else(|| format!("unknown feeder slot {slot}"))?
        };
        self.persist_slot(&st)
    }

    /// Descend one nozzle by relative `steps` (negative only), then confirm
    /// the axis settled at `target_after` (absolute steps, `0` = home) on
    /// the `:6666` Z telemetry stream. The caller must know the axis starts
    /// where the target math assumes — every sequence here starts from Z = 0,
    /// re-established by the `102w` interlock inside
    /// [`AdminState::safe_move_gantry_to`].
    ///
    /// Positive `steps` are refused outright: `HeadMode::Code00`
    /// relative/absolute is still unproven, and a positive step could drive
    /// the nozzle into the top stop if Code00 is absolute. Retracts go
    /// through [`AdminState::ensure_z_retracted`] (`102w`) instead — never
    /// through a bare `-z_steps` negation here.
    ///
    /// A descend (`steps < 0`) or any failed move clears
    /// [`AdminState::z_retracted`]: the next XY move must re-run the `102w`
    /// interlock. A single-nozzle lift back to 0 never sets it (it proves
    /// one axis, not twelve).
    fn lift_settled(
        &self,
        nozzle: NozzleIndex,
        steps: i64,
        target_after: i64,
    ) -> Result<(), String> {
        if steps > 0 {
            return Err(
                "positive-step Z raise refused: HeadMode::Code00 relative/absolute is unproven — retract via ensure_z_retracted (102w) instead"
                    .to_owned(),
            );
        }
        if steps < 0 {
            self.clear_z_retracted();
        }
        let result = (|| {
            self.router
                .head_lift_steps(HeadMode::Code00, nozzle, steps)
                .map_err(|e| format!("head Z move failed: {e:?}"))?;
            self.router
                .wait_z_telemetry_settled(target_after, Z_SETTLE_TOL_STEPS, Z_SETTLE_TIMEOUT)
                .map_err(|e| format!("Z did not settle at {target_after} steps: {e}"))?;
            Ok(())
        })();
        if result.is_err() {
            self.clear_z_retracted();
        }
        result
    }

    /// Clear [`AdminState::z_retracted`] (best-effort: a poisoned lock already
    /// means the flag is unusable, so it stays cleared by construction).
    fn clear_z_retracted(&self) {
        if let Ok(mut flag) = self.z_retracted.lock() {
            *flag = false;
        }
    }

    /// Retract ALL Z axes to safe home and confirm it — unless they are
    /// already known retracted ([`AdminState::z_retracted`]).
    ///
    /// The send (`102w` on `:2000`) is NOT fire-and-forget: the gantry must
    /// not move until every required head (dirty set; the fitted set 1–8
    /// when none descended yet) has answered with its `z<n>` zero marker
    /// on `:6666` ([`MachineRouter::wait_z_zero_reached`]). Heads 9–12 are
    /// empty and are never waited for. On success the flag is set (the next
    /// XY move skips the round-trip); on any failure it is cleared and the
    /// error is returned.
    fn ensure_z_retracted(&self) -> Result<(), String> {
        let already = *self.z_retracted.lock().map_err(|_| "z-retract lock poisoned".to_owned())?;
        if already {
            return Ok(());
        }
        let result = (|| {
            self.router
                .head_return_all_z_to_zero()
                .map_err(|e| format!("safe-Z retract failed: {e:?}"))?;
            self.router
                .wait_z_zero_reached(Z_ZERO_TIMEOUT)
                .map_err(|e| format!("safe-Z retract not confirmed before XY motion: {e}"))?;
            Ok(())
        })();
        if let Ok(mut flag) = self.z_retracted.lock() {
            *flag = result.is_ok();
        }
        result
    }

    /// Best-effort return of a part to its feeder pocket after a failed pick or
    /// failed inspection: gantry back over the pocket (the safe-Z interlock
    /// retracts all Z to 0 first, so the part is carried at safe height),
    /// descend to the pick depth, close vacuum, retract.
    ///
    /// If the descend itself fails, the nozzle position is unknown, so the
    /// retract is absolute (`102w`) rather than a blind relative lift — and the
    /// vacuum stays open (dropping a part mid-air is worse than carrying it at
    /// safe Z for the operator to recover).
    fn return_part_to_pocket(
        &self,
        nozzle: NozzleIndex,
        pick_gantry_xy: (f64, f64),
        pick_z_steps: i64,
    ) -> Result<(), String> {
        self.safe_move_gantry_to(pick_gantry_xy.0, pick_gantry_xy.1)
            .map_err(|e| format!("return-to-pocket gantry move failed: {e}"))?;
        if let Err(e) = self.lift_settled(nozzle, pick_z_steps, pick_z_steps) {
            // Best-effort absolute retract; the failure is reported below.
            let _ = self.ensure_z_retracted();
            return Err(format!("return-to-pocket descend failed: {e}"));
        }
        self.router
            .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::CLOSED)
            .map_err(|e| format!("return-to-pocket vacuum close failed: {e:?}"))?;
        // The retract is absolute (`102w`): a positive-step lift is refused
        // until the host test proves Code00 relative.
        self.ensure_z_retracted().map_err(|e| format!("return-to-pocket retract failed: {e}"))
    }

    /// Guarded relative XY move on `ZMC303X` after retracting all Z axes to safe home (`102w`).
    fn safe_move_gantry_to(&self, target_x: f64, target_y: f64) -> Result<(), String> {
        let ((xmin, xmax), (ymin, ymax)) = self.xy_limits_mm.ok_or_else(|| {
            "XY soft limits are not configured (pass --x-min/--x-max/--y-min/--y-max); refusing XY motion"
                .to_owned()
        })?;
        if !target_x.is_finite()
            || !target_y.is_finite()
            || target_x < xmin
            || target_x > xmax
            || target_y < ymin
            || target_y > ymax
        {
            return Err(format!(
                "target ({target_x:.3}, {target_y:.3}) outside XY soft limits [{xmin}..{xmax}], [{ymin}..{ymax}]"
            ));
        }

        let mut pos = self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?;
        let dx = target_x - pos.0;
        let dy = target_y - pos.1;
        if dx.hypot(dy) < 1e-4 {
            return Ok(());
        }

        // Cross-controller safety interlock: retract ALL Z axes to safe home
        // (`102w` on :2000, confirmed by the required heads' `z<n>` markers)
        // before any ZMC XY motion — unless they are already known retracted
        // (micro-jogs / Click-to-Center on already-up nozzles skip the
        // round-trip). A zero-step lift on one head is NOT a retract and must
        // never stand in for this.
        self.ensure_z_retracted()?;

        self.router.jog_xy_mm(dx, dy).map_err(|e| format!("ZMC XY move failed: {e:?}"))?;
        *pos = (target_x, target_y);
        Ok(())
    }

    /// `POST /api/admin/jog` — safe micro-jog for XY (`ZMC303X`) or per-nozzle Z/R (`:2000`).
    ///
    /// # Errors
    /// Refuses unarmed sessions, out-of-bounds XY, positive Z targets, or
    /// positive-step Z raises (`HeadMode::Code00` relative/absolute is
    /// unproven — retracts go through the `102w` path instead).
    pub fn handle_jog(&self, req: &JogReq) -> Result<(f64, f64), String> {
        let _op = self.require_armed_session()?;
        if !req.delta.is_finite() {
            return Err("non-finite jog delta".to_owned());
        }
        match req.axis.as_str() {
            "x" | "y" => {
                let (cx, cy) =
                    *self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?;
                let (tx, ty) =
                    if req.axis == "x" { (cx + req.delta, cy) } else { (cx, cy + req.delta) };
                self.safe_move_gantry_to(tx, ty)?;
                Ok((tx, ty))
            }
            "z" => {
                let head =
                    req.head_id.ok_or_else(|| "head_id (1..=12) required for Z".to_owned())?;
                let nozzle =
                    NozzleIndex::new(head).ok_or_else(|| "head_id out of 1..=12".to_owned())?;
                let deepest = req.deepest_safe_z_steps.ok_or_else(|| {
                    "deepest_safe_z_steps (negative) is mandatory for Z jog".to_owned()
                })?;
                if !PickDepth::ceiling_is_valid(deepest, -1) {
                    return Err(format!(
                        "deepest_safe_z_steps ({deepest}) must be <= 0 (negative sign missing)"
                    ));
                }
                let curr = req.current_z_steps.unwrap_or(0);
                #[allow(clippy::cast_possible_truncation)]
                let delta_steps = req.delta.round() as i64;
                // ⚠ A positive Z step is a raise, and HeadMode::Code00
                // relative/absolute is still unproven: if Code00 is
                // absolute, a positive step drives the nozzle into the top
                // stop. Refuse outright until the host test proves Code00
                // relative; retracts go through `ensure_z_retracted` (102w).
                if delta_steps > 0 {
                    return Err(
                        "positive-step Z raise refused: HeadMode::Code00 relative/absolute is unproven — retract via the 102w path instead"
                            .to_owned(),
                    );
                }
                let next = curr.saturating_add(delta_steps);
                if !PickDepth::z_step_within_ceiling(next, deepest, -1) {
                    return Err(format!("Z jog target {next} outside safe band [{deepest}, 0]"));
                }
                self.lift_settled(nozzle, delta_steps, next)
                    .map_err(|e| format!("head Z move failed: {e}"))?;
                Ok(*self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?)
            }
            "r" => {
                let head =
                    req.head_id.ok_or_else(|| "head_id (1..=12) required for R".to_owned())?;
                let nozzle =
                    NozzleIndex::new(head).ok_or_else(|| "head_id out of 1..=12".to_owned())?;
                #[allow(clippy::cast_possible_truncation)]
                let delta_steps = req.delta.round() as i64;
                self.router
                    .head_rotate_steps(HeadMode::Code00, nozzle, delta_steps)
                    .map_err(|e| format!("head R move failed: {e:?}"))?;
                Ok(*self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?)
            }
            other => Err(format!("unsupported axis {other:?}")),
        }
    }

    /// `POST /api/admin/click-center` — move `TopMark` optical centre onto clicked pixel.
    ///
    /// # Errors
    /// Refuses if `TopMark` 9-point affine calibration is not yet validated.
    pub fn handle_click_center(&self, req: &ClickCenterReq) -> Result<(f64, f64), String> {
        let _op = self.require_armed_session()?;
        let (fit, center_px) =
            (*self.top_affine.lock().map_err(|_| "affine lock poisoned".to_owned())?).ok_or_else(
                || "TopMark 9-point affine calibration is not validated yet".to_owned(),
            )?;

        let (dx, dy) = click_to_center_gantry_delta(
            &fit,
            CameraMounting::GantryMountedTop,
            center_px,
            (req.pixel_u, req.pixel_v),
        )
        .ok_or_else(|| "invalid click coordinates".to_owned())?;

        let (cx, cy) = *self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?;
        self.safe_move_gantry_to(cx + dx, cy + dy)?;
        Ok((cx + dx, cy + dy))
    }

    /// `POST /api/admin/nozzle/{head}/stamp-calibrate` — compute and persist `TopMark -> Nozzle[head]`.
    ///
    /// # Errors
    /// Refuses if `TopMark` affine is missing or dot detection fails.
    pub fn handle_stamp_calibrate(
        &self,
        req: &StampCalibrateReq,
        latest_top_frame: Option<&GrayFrame>,
    ) -> Result<TopCamNozzleOffset, String> {
        let operator = self.require_armed_session()?;
        let (fit, center_px) =
            (*self.top_affine.lock().map_err(|_| "affine lock poisoned".to_owned())?)
                .ok_or_else(|| "TopMark 9-point affine calibration required first".to_owned())?;

        let detected_px = if let Some(manual) = req.manual_click_px {
            manual
        } else {
            let frame =
                latest_top_frame.ok_or_else(|| "no live TopMark frame available".to_owned())?;
            let r_px = req.expected_radius_px.unwrap_or(24.0);
            match detect_fiducial_subpixel(frame, center_px, r_px, r_px * 0.35, 10.0) {
                MatchOutcome::Found(d) => d.position_px,
                other => return Err(format!("stamp dot not detected: {other:?}")),
            }
        };

        let sol = solve_stamp_offset(
            &fit,
            center_px,
            req.stamp_gantry_xy_mm,
            req.view_gantry_xy_mm,
            detected_px,
        )
        .ok_or_else(|| "could not solve stamp offset".to_owned())?;

        // Re-centre TopMark directly over the computed stamp spot so operator visually confirms.
        self.safe_move_gantry_to(sol.top_cam_over_stamp_xy.0, sol.top_cam_over_stamp_xy.1)?;

        let record = TopCamNozzleOffset {
            head_id: req.head_id,
            dx_mm: sol.offset_mm.0,
            dy_mm: sol.offset_mm.1,
            method: OffsetMethod::StampVerified,
            residual_um: sol.correction_mag_um,
            validated: true,
            updated_at_unix_ms: now_unix_ms(),
            calibrated_by: format!("operator:{operator}"),
        };

        let mut db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
        save_top_nozzle_offset(&mut db, &record).map_err(|e| e.to_string())?;
        Ok(record)
    }

    /// Hover height from a taught pick depth and a clearance toward zero.
    /// The result is clamped AGAIN with `<= 0`: a clearance larger than the
    /// taught depth stays at safe Z (0) instead of driving a positive step
    /// to the head board. The second element reports whether the clamp applied.
    fn hover_z_steps(baseline_z_steps: i64, clearance_steps: i64) -> (i64, bool) {
        let want = baseline_z_steps.saturating_add(clearance_steps);
        if want > 0 {
            (0, true)
        } else {
            (want, false)
        }
    }

    /// `POST /api/admin/feeder/{slot}/dry-hover` — park the NOZZLE over a feeder
    /// pocket at hover height for a visual check. Never opens vacuum, never picks.
    ///
    /// The gantry target is the pocket XY shifted by the validated `TopMark` ↔
    /// Nozzle offset (the nozzle, not the camera, sits over the pocket), so the
    /// offset must be stamp-verified first. A measured slot descends to
    /// `baseline_z_steps + clearance_steps` toward zero, clamped AGAIN with
    /// `<= 0` so a clearance larger than the taught depth can never drive a
    /// positive step to the head board; a seed slot (no taught depth) never
    /// descends and hovers at safe Z.
    ///
    /// # Errors
    /// Refuses unarmed sessions, unknown/invalidated slots, unvalidated nozzle
    /// offsets, negative clearances, missing XY limits, and measured slots
    /// with no taught pick depth for this head.
    pub fn handle_dry_hover(&self, slot: u8, req: &DryHoverReq) -> Result<DryHoverResp, String> {
        let _op = self.require_armed_session()?;
        let nozzle =
            NozzleIndex::new(req.head_id).ok_or_else(|| "head_id out of 1..=12".to_owned())?;
        let head_id = HeadId(req.head_id);
        let clearance = req.clearance_steps.unwrap_or(DEFAULT_HOVER_CLEARANCE_STEPS);
        if clearance < 0 {
            return Err("clearance_steps must be >= 0 (toward zero from the pick depth)".to_owned());
        }
        let nozzle_off = {
            let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
            load_top_nozzle_offset(&db, req.head_id)
                .map_err(|e| e.to_string())?
                .filter(|o| o.validated)
                .ok_or_else(|| {
                    format!("TopMark -> Nozzle {} offset is not stamp-verified yet", req.head_id)
                })?
        };
        let (pocket_xy, baseline, source) = {
            let bank = self.feeders.lock().map_err(|_| "feeder lock poisoned".to_owned())?;
            let st =
                bank.get(slot).cloned().ok_or_else(|| format!("unknown feeder slot {slot}"))?;
            match st.calibration {
                FeederCalibration::Measured { pick_x_mm, pick_y_mm, pick_depth, .. } => {
                    let baseline = pick_depth.resolve_steps(head_id).ok_or_else(|| {
                        format!(
                            "feeder slot {slot} has no taught pick depth for head {}",
                            req.head_id
                        )
                    })?;
                    ((pick_x_mm, pick_y_mm), Some(baseline), "measured")
                }
                FeederCalibration::Invalidated { reason, .. } => {
                    return Err(format!(
                        "feeder slot {slot} is invalidated ({reason:?}); re-teach before dry-hover"
                    ))
                }
                FeederCalibration::NotMeasured => match st.legacy_seed_xy_mm {
                    Some((sx, sy)) => ((sx, sy), None, "table_seed"),
                    None => {
                        return Err(format!(
                            "feeder slot {slot} has no measured pick point and no table seed to hover over"
                        ))
                    }
                },
            }
        };
        // The nozzle — not the camera — sits over the pocket.
        let gantry_xy =
            top_cam_to_nozzle_gantry_xy(pocket_xy, (nozzle_off.dx_mm, nozzle_off.dy_mm));
        self.safe_move_gantry_to(gantry_xy.0, gantry_xy.1)?;
        let (hover_z_steps, hover_z_clamped) = match baseline {
            Some(base) => Self::hover_z_steps(base, clearance),
            None => (0, false),
        };
        if hover_z_steps < 0 {
            self.lift_settled(nozzle, hover_z_steps, hover_z_steps)
                .map_err(|e| format!("dry-hover descend failed: {e}"))?;
        }
        Ok(DryHoverResp { gantry_xy_mm: gantry_xy, source, hover_z_steps, hover_z_clamped })
    }

    /// `POST /api/admin/part/release` — explicitly release a part still held
    /// on a nozzle tip (e.g. after a failed return-to-pocket, or a part the
    /// operator wants to discard instead of placing).
    ///
    /// The held part rides the nozzle, so the sequence is: retract ALL Z to
    /// zero first (with the required heads' `z<n>` confirmation — the part
    /// rises with the nozzle instead of dragging across the board), move to
    /// the operator-chosen park point if one was given, then close the vacuum.
    /// The part drops from full Z height at the park point: park over a
    /// tray or bin, never over the board or a feeder. There is no taught
    /// Reject station on this machine — the operator chooses the point.
    ///
    /// ⚠ Vacuum polarity (`ValveSignal::CLOSED` here) is IL-derived and
    /// unconfirmed on hardware; the 1-minute on-host test (audio check
    /// `10188k` vs `10188q` first — `k` = active, so `10188k` is pump ON —
    /// then `001k` vs `001q` on nozzle 1 with the pump really on) must close
    /// it before the first verify-pick.
    ///
    /// # Errors
    /// Refuses unarmed sessions and missing XY limits (when a park point
    /// was given).
    pub fn handle_part_release(&self, req: &PartReleaseReq) -> Result<PartReleaseResp, String> {
        let _op = self.require_armed_session()?;
        let nozzle =
            NozzleIndex::new(req.head_id).ok_or_else(|| "head_id out of 1..=12".to_owned())?;
        // Retract first: the part rises with the nozzle instead of dragging.
        self.ensure_z_retracted()?;
        let (park, moved) = match req.park_xy_mm {
            Some((x, y)) => {
                self.safe_move_gantry_to(x, y)?;
                ((x, y), true)
            }
            None => {
                (*self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?, false)
            }
        };
        self.router
            .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::CLOSED)
            .map_err(|e| format!("vacuum close failed: {e:?}"))?;
        Ok(PartReleaseResp { released_over_xy_mm: park, moved_to_park: moved })
    }

    /// `POST /api/admin/feeder/{slot}/verify-pick` — test pick + bottom-camera proof.
    /// Picks the part, inspects it on `BottomComponent`, returns the part to its
    /// feeder pocket, and reports the nozzle-frame offset in micrometres.
    ///
    /// # Errors
    /// Refuses unarmed sessions, unconfigured bottom station / affine, gate
    /// failures, missing fresh bottom frame, or vision failure. On any failure
    /// after a successful pick, the part is returned to its feeder pocket.
    pub fn handle_verify_pick(
        &self,
        slot: u8,
        req: &VerifyPickReq,
        latest_bottom_frame: Option<&GrayFrame>,
    ) -> Result<VerifyPickResp, String> {
        let _op = self.require_armed_session()?;
        let nozzle =
            NozzleIndex::new(req.head_id).ok_or_else(|| "head_id out of 1..=12".to_owned())?;
        let head_id = HeadId(req.head_id);
        let bottom_station = (*self
            .bottom_cam_center_xy_mm
            .lock()
            .map_err(|_| "bottom-cam lock poisoned".to_owned())?)
        .ok_or_else(|| {
            "bottom camera station is not configured (pass --bottom-cam-x/--bottom-cam-y)"
                .to_owned()
        })?;

        // Gate: feeder must admit, and the TopMark -> Nozzle offset must be validated.
        let pick = {
            let bank = self.feeders.lock().map_err(|_| "feeder lock poisoned".to_owned())?;
            bank.admits(slot, &req.expected_part, head_id)
                .map_err(|r| format!("feeder gate refused verify-pick: {r:?}"))?
        };
        let nozzle_off = {
            let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
            load_top_nozzle_offset(&db, req.head_id)
                .map_err(|e| e.to_string())?
                .filter(|o| o.validated)
                .ok_or_else(|| {
                    format!("TopMark -> Nozzle {} offset is not stamp-verified yet", req.head_id)
                })?
        };
        let (bot_fit, bot_center) =
            (*self.bottom_affine.lock().map_err(|_| "bottom affine lock poisoned".to_owned())?)
                .ok_or_else(|| "BottomComponent 9-point affine calibration required".to_owned())?;

        let pick_gantry = top_cam_to_nozzle_gantry_xy(
            (pick.x_mm, pick.y_mm),
            (nozzle_off.dx_mm, nozzle_off.dy_mm),
        );
        // Pick: gantry -> open vacuum -> descend (settle) -> retract (settle).
        self.safe_move_gantry_to(pick_gantry.0, pick_gantry.1)?;
        self.router
            .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::OPEN)
            .map_err(|e| format!("vacuum open failed: {e:?}"))?;
        if let Err(e) = self.lift_settled(nozzle, pick.z_steps, pick.z_steps) {
            let _ = self
                .router
                .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::CLOSED);
            let _ = self.ensure_z_retracted();
            return Err(format!("pick Z descend failed: {e}"));
        }
        // Retract is absolute (`102w`): a positive-step lift is refused until
        // the host test proves Code00 relative. The vacuum stays open on
        // failure (do not drop the part).
        if let Err(e) = self.ensure_z_retracted() {
            return Err(format!("pick Z retract failed: {e}"));
        }

        // Inspect on the BottomComponent camera.
        self.safe_move_gantry_to(bottom_station.0, bottom_station.1)?;
        let frame = latest_bottom_frame
            .ok_or_else(|| "no fresh BottomComponent frame available".to_owned())?;
        let det = match align_chip_subpixel(frame, None, true, 10.0) {
            MatchOutcome::Found(d) => d,
            other => {
                let mut err = format!("bottom vision alignment failed: {other:?}");
                if let Err(e) = self.record_pick_result(slot, false) {
                    err = format!("{err}; pick-result store write failed: {e}");
                }
                if let Err(re) = self.return_part_to_pocket(nozzle, pick_gantry, pick.z_steps) {
                    err = format!("{err}; part return also failed: {re}");
                }
                return Err(err);
            }
        };
        let (part_dx, part_dy) =
            bot_fit.map_offset(det.position_px.0 - bot_center.0, det.position_px.1 - bot_center.1);
        let resp = VerifyPickResp {
            dx_um: part_dx * 1000.0,
            dy_um: part_dy * 1000.0,
            angle_deg: det.angle_deg,
        };
        // Return the part to its pocket so the machine is clean for the next test.
        self.return_part_to_pocket(nozzle, pick_gantry, pick.z_steps).map_err(|e| {
            format!(
                "pick proof OK (dx {:.1} um, dy {:.1} um) but part return failed: {e}",
                resp.dx_um, resp.dy_um
            )
        })?;
        self.record_pick_result(slot, true)?;
        Ok(resp)
    }

    /// `POST /api/admin/feeder/{slot}/nudge` — apply bounded Bottom-Camera proof offset to a feeder.
    ///
    /// # Errors
    /// Refuses if slot is uncalibrated or nudge exceeds `max_single_nudge_mm`.
    pub fn handle_feeder_nudge(
        &self,
        slot: u8,
        req: &FeederNudgeReq,
    ) -> Result<(f64, f64), String> {
        let operator = self.require_armed_session()?;
        let mut bank = self.feeders.lock().map_err(|_| "feeder lock poisoned".to_owned())?;
        let st = bank.get(slot).cloned().ok_or_else(|| format!("unknown feeder slot {slot}"))?;

        let (cur_x, cur_y, pick_depth) = match &st.calibration {
            FeederCalibration::Measured { pick_x_mm, pick_y_mm, pick_depth, .. } => {
                (*pick_x_mm, *pick_y_mm, pick_depth.clone())
            }
            other => {
                return Err(format!(
                    "feeder slot {slot} must be Measured before nudging (current: {other:?})"
                ))
            }
        };

        let bottom_mm = (req.bottom_offset_um.0 / 1000.0, req.bottom_offset_um.1 / 1000.0);
        let nudge = compute_feeder_nudge(
            (cur_x, cur_y),
            bottom_mm,
            req.pick_angle_deg,
            req.inspect_angle_deg,
            self.max_single_nudge_mm,
        )
        .map_err(|e| format!("nudge refused: {e:?}"))?;

        let mut updated = st;
        updated.calibration = FeederCalibration::Measured {
            pick_x_mm: nudge.new_pick_xy_mm.0,
            pick_y_mm: nudge.new_pick_xy_mm.1,
            pick_depth,
            at_unix_millis: now_unix_ms(),
            calibrated_by: format!("nudge:{operator}"),
        };
        // Persist before the in-memory upsert: a failed write leaves the bank
        // untouched instead of ahead of the store.
        self.persist_slot(&updated)?;
        bank.upsert(updated);
        Ok(nudge.new_pick_xy_mm)
    }

    /// `POST /api/admin/board/fiducials/align` — solve rigid board transform with `ScalePolicy::Fixed`.
    ///
    /// # Errors
    /// Refuses out-of-bounds rotation/translation or residuals exceeding `max_residual_um`.
    pub fn handle_board_fiducial_align(
        &self,
        req: &BoardFiducialAlignReq,
    ) -> Result<(Alignment, f64), String> {
        let _op = self.require_armed_session()?;
        let marks: Vec<Fiducial> = req
            .marks
            .iter()
            .map(|&(nom, meas)| match meas {
                Some(m) => Fiducial::measured(nom, m),
                None => Fiducial::unmeasured(nom),
            })
            .collect();

        let bounds = AlignmentBounds {
            max_rotation_deg: req.max_rotation_deg,
            max_translation_mm: req.max_translation_mm,
            scale: ScalePolicy::Fixed,
        };
        let aln = align_fiducials(&marks, bounds)
            .map_err(|e| format!("board fiducial alignment refused: {e:?}"))?;
        let max_res_um = aln.residuals(&marks).into_iter().fold(0.0_f64, f64::max) * 1000.0;

        if max_res_um > req.max_residual_um {
            return Err(format!(
                "fiducial residual {max_res_um:.1} um exceeds limit {:.1} um — possible wrong-feature lock",
                req.max_residual_um
            ));
        }

        let mut active =
            self.active_board_alignment.lock().map_err(|_| "alignment lock poisoned".to_owned())?;
        *active = Some(aln);
        Ok((aln, max_res_um))
    }

    /// `POST /api/admin/place/verify-pad` — Dry-Verify: move `TopMark` over transformed pad and
    /// return exact live overlay box dimensions without lowering any nozzle.
    ///
    /// # Errors
    /// Refuses if board fiducial alignment or `TopMark` affine is missing.
    pub fn handle_verify_pad(&self, req: &VerifyPadReq) -> Result<VerifyPadResp, String> {
        let _op = self.require_armed_session()?;
        let aln = (*self
            .active_board_alignment
            .lock()
            .map_err(|_| "alignment lock poisoned".to_owned())?)
        .ok_or_else(|| "run board fiducial alignment before Dry-Verify on pads".to_owned())?;
        let (fit, center_px) =
            (*self.top_affine.lock().map_err(|_| "affine lock poisoned".to_owned())?)
                .ok_or_else(|| "TopMark 9-point affine calibration required".to_owned())?;

        let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
        let settings = resolve_placement_settings(&db, &req.refdes, &req.package)
            .map_err(|e| e.to_string())?;
        drop(db);

        let (tx, ty) = aln.apply((req.place_x_mm, req.place_y_mm));
        let (trim_x, trim_y, trim_a) = settings
            .as_ref()
            .map_or((0.0, 0.0, 0.0), |s| (s.trim_x_mm, s.trim_y_mm, s.trim_angle_deg));
        let target_xy = (tx + trim_x, ty + trim_y);
        let total_angle = req.rotation_deg + aln.rotation_correction_deg() + trim_a;

        // Park TopMark directly above the pad (no nozzle moves).
        self.safe_move_gantry_to(target_xy.0, target_xy.1)?;

        let ov = build_pad_verify_overlay(
            &fit,
            center_px,
            req.part_width_mm,
            req.part_height_mm,
            total_angle,
        )
        .ok_or_else(|| "invalid component dimensions or affine scale".to_owned())?;

        Ok(VerifyPadResp {
            target_machine_xy_mm: target_xy,
            total_angle_deg: total_angle,
            overlay_center_px: ov.center_px,
            overlay_width_px: ov.width_px,
            overlay_height_px: ov.height_px,
            overlay_angle_deg: ov.angle_deg,
        })
    }

    /// `POST /api/admin/place/settings` — save validated negative-Z placement settings.
    ///
    /// # Errors
    /// Refuses positive Z bounds or out-of-band blow duration.
    pub fn handle_save_placement_settings(&self, mut s: PlacementSettings) -> Result<(), String> {
        let operator = self.require_armed_session()?;
        s.updated_at_unix_ms = now_unix_ms();
        s.calibrated_by = format!("operator:{operator}");
        let mut db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
        save_placement_settings(&mut db, &s)
    }

    /// `POST /api/admin/camera/{cam}/nine-point` — save a nine-point affine fit
    /// (persisted to SQLite and loaded into memory immediately, so
    /// click-to-center / stamp / verify-pad / trial-place work without a
    /// restart).
    ///
    /// Accepts exactly one of `samples` (nine 9-point samples, fitted here
    /// with `fit_and_accept`) or `fit` (a ready-made fit with its residual).
    /// `bound_mm` is the acceptance bound in both forms: a samples fit must
    /// explain its samples within it (else refused), a ready fit is stored
    /// `validated` only when `max_residual_mm <= bound_mm`. An unvalidated
    /// save is recorded but loads as absent and clears the in-memory fit, so
    /// the service refuses honestly until a validated fit is saved.
    ///
    /// # Errors
    /// Refuses unarmed sessions, unknown cameras, non-finite values, a
    /// non-positive bound, a sample count other than nine, or a fit that
    /// misses its bound.
    pub fn handle_save_nine_point(
        &self,
        cam: &str,
        req: &NinePointSaveReq,
    ) -> Result<CameraAffineCalibration, String> {
        let _op = self.require_armed_session()?;
        let camera = match cam {
            "top" => "top",
            "bottom" => "bottom",
            _ => return Err(format!("unknown camera {cam:?} (expected top|bottom)")),
        };
        if !req.bound_mm.is_finite() || req.bound_mm <= 0.0 {
            return Err("bound_mm must be a positive finite number".to_owned());
        }
        if !req.optical_center_px.0.is_finite() || !req.optical_center_px.1.is_finite() {
            return Err("optical_center_px must be finite".to_owned());
        }
        let (fit, max_residual_mm, validated) =
            match (&req.samples, &req.fit) {
                (Some(samples), None) => {
                    if samples.len() != 9 {
                        return Err(format!(
                            "nine-point needs exactly 9 samples, got {}",
                            samples.len()
                        ));
                    }
                    let converted: Vec<CalibrationSample> = samples
                        .iter()
                        .map(|s| CalibrationSample {
                            machine_x_mm: s.machine_x_mm,
                            machine_y_mm: s.machine_y_mm,
                            pixel_u: s.pixel_u,
                            pixel_v: s.pixel_v,
                        })
                        .collect();
                    if !converted.iter().all(|s| {
                        s.machine_x_mm.is_finite()
                            && s.machine_y_mm.is_finite()
                            && s.pixel_u.is_finite()
                            && s.pixel_v.is_finite()
                    }) {
                        return Err("nine-point samples must be finite".to_owned());
                    }
                    let (fit, residuals) = fit_and_accept(&converted, req.bound_mm)
                        .map_err(|e| format!("nine-point fit refused: {e:?}"))?;
                    (fit, residuals.max_mm, true)
                }
                (None, Some(ready)) => {
                    let coeffs = [ready.a, ready.b, ready.c, ready.d, ready.e, ready.f];
                    if !coeffs.iter().all(|v| v.is_finite()) {
                        return Err("fit coefficients must be finite".to_owned());
                    }
                    if !ready.max_residual_mm.is_finite() || ready.max_residual_mm < 0.0 {
                        return Err("max_residual_mm must be >= 0 and finite".to_owned());
                    }
                    let fit = AffineFit {
                        a: ready.a,
                        b: ready.b,
                        c: ready.c,
                        d: ready.d,
                        e: ready.e,
                        f: ready.f,
                    };
                    (fit, ready.max_residual_mm, ready.max_residual_mm <= req.bound_mm)
                }
                _ => return Err(
                    "nine-point needs exactly one of samples (9-point run) or fit (ready-made fit)"
                        .to_owned(),
                ),
            };
        let record = CameraAffineCalibration {
            camera: camera.to_owned(),
            fit,
            optical_center_px: req.optical_center_px,
            max_residual_mm,
            validated,
            updated_at_unix_ms: now_unix_ms(),
        };
        {
            let mut db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
            save_camera_affine_calibration(&mut db, &record).map_err(|e| e.to_string())?;
        }
        // Load into memory immediately so click-center / stamp / verify-pad /
        // trial-place work without a restart. An unvalidated save clears the
        // slot: the next restart would load it as absent, so the session must
        // refuse honestly right away too.
        let slot = if camera == "top" { &self.top_affine } else { &self.bottom_affine };
        let mut guard = slot.lock().map_err(|_| "affine lock poisoned".to_owned())?;
        *guard = if validated { Some((fit, req.optical_center_px)) } else { None };
        Ok(record)
    }

    /// `POST /api/admin/place/trial-place` (`试贴`) — single-part pick -> bottom vision align ->
    /// guarded negative-Z place -> optional immediate `TopMark` post-place visual inspection.
    ///
    /// Vacuum and blow are really transmitted (not computed and discarded): vacuum
    /// OPEN/CLOSED via the router, blow via [`MachineRouter::head_blow`] (one call
    /// runs the full 3-stage vendor sequence: `1022r`, 58 ms gap, `10<t>Q`,
    /// then the per-nozzle pulse). On any failure after a
    /// successful pick, the part is returned to its feeder pocket.
    ///
    /// # Errors
    /// Refuses if feeder gate fails, nozzle offset is unvalidated, board alignment is absent,
    /// or place Z violates `[deepest_safe_z_steps, 0]`.
    pub fn handle_trial_place(
        &self,
        req: &TrialPlaceReq,
        latest_bottom_frame: Option<&GrayFrame>,
    ) -> Result<(f64, f64, f64), String> {
        let _op = self.require_armed_session()?;
        let nozzle =
            NozzleIndex::new(req.head_id).ok_or_else(|| "head_id out of 1..=12".to_owned())?;
        let head_id = HeadId(req.head_id);

        // 1. Gate: feeder must be admitted (calibrated + safe negative pick Z).
        let pick = {
            let bank = self.feeders.lock().map_err(|_| "feeder lock poisoned".to_owned())?;
            bank.admits(req.feeder_slot, &req.expected_part, head_id)
                .map_err(|r| format!("feeder gate refused trial-place: {r:?}"))?
        };

        // 2. Gate: validated TopMark -> Nozzle offset + validated board alignment + place settings.
        let (nozzle_off, place_cfg, place_z_steps) = {
            let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
            let off = load_top_nozzle_offset(&db, req.head_id)
                .map_err(|e| e.to_string())?
                .filter(|o| o.validated)
                .ok_or_else(|| {
                    format!("TopMark -> Nozzle {} offset is not stamp-verified yet", req.head_id)
                })?;
            let cfg = resolve_placement_settings(&db, &req.refdes, &req.package)
                .map_err(|e| e.to_string())?
                .ok_or_else(|| "no placement_settings taught for this board/package".to_owned())?;
            let z = cfg
                .resolve_place_z_steps(req.head_z_trim_steps)
                .map_err(|e| format!("place Z safety gate refused: {e:?}"))?;
            (off, cfg, z)
        };

        let aln = (*self
            .active_board_alignment
            .lock()
            .map_err(|_| "alignment lock poisoned".to_owned())?)
        .ok_or_else(|| "board fiducial alignment required before trial-place".to_owned())?;

        // 3. Pick at feeder: gantry = feeder_xy + nozzle_offset -> open vacuum -> descend Z.
        let pick_gantry = top_cam_to_nozzle_gantry_xy(
            (pick.x_mm, pick.y_mm),
            (nozzle_off.dx_mm, nozzle_off.dy_mm),
        );
        self.safe_move_gantry_to(pick_gantry.0, pick_gantry.1)?;
        self.router
            .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::OPEN)
            .map_err(|e| format!("vacuum open failed: {e:?}"))?;
        if let Err(e) = self.lift_settled(nozzle, pick.z_steps, pick.z_steps) {
            let _ = self
                .router
                .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::CLOSED);
            let _ = self.ensure_z_retracted();
            return Err(format!("pick Z descend failed: {e}"));
        }
        // Retract to safe Z before moving to bottom camera — absolute
        // (`102w`), never a positive-step lift (Code00 relative/absolute
        // unproven).
        if let Err(e) = self.ensure_z_retracted() {
            return Err(format!("pick Z retract failed: {e}"));
        }

        // 4. Inspect on BottomComponent camera and align sub-pixel.
        let bottom_station = (*self
            .bottom_cam_center_xy_mm
            .lock()
            .map_err(|_| "bottom-cam lock poisoned".to_owned())?)
        .ok_or_else(|| {
            "bottom camera station is not configured (pass --bottom-cam-x/--bottom-cam-y)"
                .to_owned()
        })?;
        self.safe_move_gantry_to(bottom_station.0, bottom_station.1)?;
        let frame = latest_bottom_frame
            .ok_or_else(|| "no fresh BottomComponent frame available".to_owned())?;
        let det = match align_chip_subpixel(frame, None, true, 10.0) {
            MatchOutcome::Found(d) => d,
            other => {
                let mut err = format!("bottom vision alignment failed: {other:?}");
                if let Err(e) = self.record_pick_result(req.feeder_slot, false) {
                    err = format!("{err}; pick-result store write failed: {e}");
                }
                if let Err(re) = self.return_part_to_pocket(nozzle, pick_gantry, pick.z_steps) {
                    err = format!("{err}; part return also failed: {re}");
                }
                return Err(err);
            }
        };

        let (bot_fit, bot_center) =
            (*self.bottom_affine.lock().map_err(|_| "bottom affine lock poisoned".to_owned())?)
                .ok_or_else(|| "BottomComponent 9-point affine calibration required".to_owned())?;
        let (part_dx, part_dy) =
            bot_fit.map_offset(det.position_px.0 - bot_center.0, det.position_px.1 - bot_center.1);

        // 5. Compute compensated final placement pose (board fiducial + trim + bottom vision).
        let (bx, by) = aln.apply((req.cad_pose.0, req.cad_pose.1));
        let target_angle =
            req.cad_pose.2 + aln.rotation_correction_deg() + place_cfg.trim_angle_deg;
        let dtheta = target_angle - det.angle_deg;
        let rad = dtheta.to_radians();
        let rot_dx = part_dx * rad.cos() - part_dy * rad.sin();
        let rot_dy = part_dx * rad.sin() + part_dy * rad.cos();

        let pad_xy = (bx + place_cfg.trim_x_mm - rot_dx, by + place_cfg.trim_y_mm - rot_dy);
        let place_gantry =
            top_cam_to_nozzle_gantry_xy(pad_xy, (nozzle_off.dx_mm, nozzle_off.dy_mm));

        self.safe_move_gantry_to(place_gantry.0, place_gantry.1)?;
        if let Err(e) = self.lift_settled(nozzle, place_z_steps, place_z_steps) {
            // Part still on the nozzle over the board: take it back to the pocket.
            let mut err = format!("place Z descend failed: {e}");
            if let Err(re) = self.return_part_to_pocket(nozzle, pick_gantry, pick.z_steps) {
                err = format!("{err}; part return also failed: {re}");
            }
            return Err(err);
        }

        if place_cfg.place_dwell_ms > 0 {
            std::thread::sleep(Duration::from_millis(place_cfg.place_dwell_ms));
        }

        // Release: close vacuum, optional synchronised blow (one call runs
        // the full 3-stage vendor sequence: `1022r`, 58 ms gap, `10<t>Q`,
        // then the `00<n+12>k -> sleep -> q` pulse sequence).
        if let Err(e) = self
            .router
            .set_head_valve(HeadValve::new(ValveBankId::Vacuum, nozzle), ValveSignal::CLOSED)
        {
            let mut err = format!("vacuum close failed: {e:?}");
            if let Err(re) = self.return_part_to_pocket(nozzle, pick_gantry, pick.z_steps) {
                err = format!("{err}; part return also failed: {re}");
            }
            return Err(err);
        }
        if place_cfg.blow_enabled && place_cfg.blow_time_ms > 0 {
            if let Err(e) =
                self.router.head_blow(nozzle, Duration::from_millis(place_cfg.blow_time_ms))
            {
                // The part is already released on the pad; only the puff failed.
                return Err(format!("part placed but blow-off failed: {e:?} (puff did not run)"));
            }
        }

        // Retract is absolute (`102w`): a positive-step lift is refused until
        // the host test proves Code00 relative.
        if let Err(e) = self.ensure_z_retracted() {
            return Err(format!(
                "part placed but place Z retract failed: {e} (nozzle may still be down on the part)"
            ));
        }
        self.record_pick_result(req.feeder_slot, true)
            .map_err(|e| format!("place succeeded but pick-result store write failed: {e}"))?;

        // 6. Optional immediate post-place inspection: bring TopMark directly over the placed part.
        if req.inspect_after_place {
            let cam_xy =
                nozzle_to_top_cam_gantry_xy(place_gantry, (nozzle_off.dx_mm, nozzle_off.dy_mm));
            self.safe_move_gantry_to(cam_xy.0, cam_xy.1)?;
        }

        Ok((pad_xy.0, pad_xy.1, target_angle))
    }

    // -----------------------------------------------------------------------
    // SMT Studio calibration tab (`/api/calibration/*`) + autofocus
    // (`/api/camera/{cam}/autofocus`).
    //
    // These surface the same stores the Admin Teach panel uses (FeederBank,
    // CameraSettings, nine-point fits, PlacementSettings) in the Studio's own
    // calibration tab. Nothing here duplicates store logic: the bank, the
    // settings repository and the affine tables stay authoritative, and every
    // motion goes through the same armed-session gate and 102w retract as the
    // admin flows.
    // -----------------------------------------------------------------------

    /// `GET /api/calibration/get` — the Studio calibration tab's real state:
    /// per-nozzle taught focus (`BottomComponent`), stamp-verified
    /// TopMark→Nozzle offsets, nine-point fits, the placement ceiling, the
    /// bottom-camera station, and all 80 feeder slot states.
    ///
    /// A nozzle with no stored focus row reports `focus_z_steps: null` — "not
    /// taught", never a default. The legacy `600` in the page's static table is
    /// an unvalidated camera-focus estimate, not a measurement.
    ///
    /// # Errors
    /// Lock poisoning or SQLite failure.
    pub fn calibration_matrix(&self) -> Result<serde_json::Value, String> {
        let mut nozzles = serde_json::Map::new();
        for head in 1..=12_u8 {
            let focus = {
                let store =
                    self.bank_store.lock().map_err(|_| "bank store lock poisoned".to_owned())?;
                store.load_camera_settings(CameraId::BottomComponent, &format!("nozzle:{head}"))?
            };
            let offset = {
                let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
                load_top_nozzle_offset(&db, head).map_err(|e| e.to_string())?
            };
            nozzles.insert(
                head.to_string(),
                serde_json::json!({
                    "focus_z_steps": focus.as_ref().map(|s| s.focus_z_steps),
                    "focus_score": focus.as_ref().map(|s| s.last_focus_score),
                    "focus_calibrated_by": focus.as_ref().map(|s| s.calibrated_by.clone()),
                    "focus_updated_at_unix_ms": focus.as_ref().map(|s| s.updated_at_unix_ms),
                    "top_offset": offset.as_ref().map(|o| serde_json::json!({
                        "dx_mm": o.dx_mm,
                        "dy_mm": o.dy_mm,
                        "method": o.method.as_str(),
                        "residual_um": o.residual_um,
                        "validated": o.validated,
                    })),
                }),
            );
        }
        let mut feeders = serde_json::Map::new();
        {
            let bank = self.feeders.lock().map_err(|_| "feeder lock poisoned".to_owned())?;
            for slot in 1..=80_u8 {
                let Some(state) = bank.get(slot) else { continue };
                let (state_name, reason, pick_xy_mm, pick_depth_steps) = match &state.calibration {
                    FeederCalibration::NotMeasured => ("NotTaught", None, None, None),
                    FeederCalibration::Measured { pick_x_mm, pick_y_mm, pick_depth, .. } => {
                        let depth = match pick_depth {
                            PickDepth::NotTaught => None,
                            PickDepth::TaughtSteps { baseline_steps, .. } => Some(*baseline_steps),
                        };
                        ("Measured", None, Some((*pick_x_mm, *pick_y_mm)), depth)
                    }
                    FeederCalibration::Invalidated { reason, .. } => {
                        ("Invalidated", Some(format!("{reason:?}")), None, None)
                    }
                };
                feeders.insert(
                    slot.to_string(),
                    serde_json::json!({
                        "state": state_name,
                        "reason": reason,
                        "pick_xy_mm": pick_xy_mm.map(|(x, y)| [x, y]),
                        "pick_depth_steps": pick_depth_steps,
                        "consecutive_failures": state.consecutive_failures,
                        "loaded_part": state.loaded_part,
                    }),
                );
            }
        }
        let (top_nine, bottom_nine, deepest) = {
            let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
            let top = load_camera_affine_calibration(&db, "top").map_err(|e| e.to_string())?;
            let bottom =
                load_camera_affine_calibration(&db, "bottom").map_err(|e| e.to_string())?;
            let deepest = resolve_placement_settings(&db, "", "")
                .map_err(|e| e.to_string())?
                .map(|s| s.deepest_safe_z_steps);
            (top, bottom, deepest)
        };
        let nine = |c: Option<CameraAffineCalibration>| {
            c.map(|c| {
                serde_json::json!({
                    "validated": c.validated,
                    "max_residual_mm": c.max_residual_mm,
                    "updated_at_unix_ms": c.updated_at_unix_ms,
                })
            })
        };
        let bottom_station = *self
            .bottom_cam_center_xy_mm
            .lock()
            .map_err(|_| "bottom-cam lock poisoned".to_owned())?;
        Ok(serde_json::json!({
            "nozzles": nozzles,
            "feeders": feeders,
            "nine_point": { "top": nine(top_nine), "bottom": nine(bottom_nine) },
            "deepest_safe_z_steps": deepest,
            "bottom_cam_xy_mm": bottom_station.map(|(x, y)| [x, y]),
        }))
    }

    /// `POST /api/calibration/save` — persist taught focus positions from the
    /// Studio matrix.
    ///
    /// Requires the armed session (a calibration write). Each nozzle is
    /// validated independently: a positive `focus_z_steps` is the unvalidated
    /// legacy convention and is refused per nozzle, never stored; the response
    /// lists what was saved and what was refused with the reason, so the page
    /// can show both.
    ///
    /// # Errors
    /// Refuses unarmed sessions, unknown nozzle keys, or lock/SQLite failure.
    pub fn save_calibration_focus(
        &self,
        req: &CalibrationSaveReq,
    ) -> Result<serde_json::Value, String> {
        let operator = self.require_armed_session()?;
        let mut saved: Vec<u8> = Vec::new();
        let mut refused = serde_json::Map::new();
        for (key, entry) in &req.nozzles {
            let nozzle: u8 = match key.parse() {
                Ok(n) if (1..=12).contains(&n) => n,
                _ => {
                    refused.insert(
                        key.clone(),
                        serde_json::Value::String(format!(
                            "unknown nozzle key {key:?} (expected \"1\"..=\"12\")"
                        )),
                    );
                    continue;
                }
            };
            if entry.focus_z_steps >= 0 {
                refused.insert(
                    key.clone(),
                    serde_json::Value::String(format!(
                        "focus_z_steps {} is not a descent: focus is in motor steps, \
                         descent is negative — a positive value is the unvalidated legacy \
                         convention, not a taught position",
                        entry.focus_z_steps
                    )),
                );
                continue;
            }
            let context = format!("nozzle:{nozzle}");
            let mut settings = {
                let store =
                    self.bank_store.lock().map_err(|_| "bank store lock poisoned".to_owned())?;
                store.load_camera_settings(CameraId::BottomComponent, &context)?
            };
            match settings.as_mut() {
                Some(s) => {
                    s.focus_z_steps = entry.focus_z_steps;
                    s.calibrated_by = format!("operator:{operator}");
                    s.updated_at_unix_ms = now_unix_ms();
                }
                None => {
                    // First focus for this nozzle: exposure/gain are the capture
                    // defaults (the capture loop owns exposure until auto-exposure
                    // lands; the stored values are informational, not a drive).
                    settings = Some(CameraSettings {
                        camera_id: camera_db_key(CameraId::BottomComponent).to_owned(),
                        context_id: context,
                        exposure_us: 4000.0,
                        gain_db: 0.0,
                        focus_z_steps: entry.focus_z_steps,
                        led_on: true,
                        last_focus_score: 0.0,
                        updated_at_unix_ms: now_unix_ms(),
                        calibrated_by: format!("operator:{operator}"),
                    });
                }
            }
            let s = settings.expect("set above");
            {
                let mut store =
                    self.bank_store.lock().map_err(|_| "bank store lock poisoned".to_owned())?;
                store.save_camera_settings(&s)?;
            }
            saved.push(nozzle);
        }
        saved.sort_unstable();
        Ok(serde_json::json!({ "saved": saved, "refused": refused }))
    }

    /// `POST /api/calibration/move-to-bottom-cam` — move the gantry so the
    /// selected nozzle sits over the `BottomComponent` camera, then return the
    /// gantry position.
    ///
    /// Requires the armed session and a taught bottom-camera station. The
    /// station is used verbatim (the verify-pick / trial-place convention: the
    /// station is the taught nozzle's position). The move goes through the
    /// 102w safe-Z interlock in [`AdminState::safe_move_gantry_to`].
    ///
    /// # Errors
    /// Refuses unarmed sessions, an unknown nozzle, an unconfigured station or
    /// XY limits, or a target outside the limits.
    pub fn move_nozzle_to_bottom_cam(
        &self,
        req: &MoveToBottomCamReq,
    ) -> Result<serde_json::Value, String> {
        let _op = self.require_armed_session()?;
        let _nozzle =
            NozzleIndex::new(req.nozzle).ok_or_else(|| "nozzle out of 1..=12".to_owned())?;
        let station = (*self
            .bottom_cam_center_xy_mm
            .lock()
            .map_err(|_| "bottom-cam lock poisoned".to_owned())?)
        .ok_or_else(|| {
            "bottom camera station is not configured (pass --bottom-cam-x/--bottom-cam-y, \
             or set it in the Studio calibration tab)"
                .to_owned()
        })?;
        self.safe_move_gantry_to(station.0, station.1)?;
        let (x, y) = *self.gantry_xy_mm.lock().map_err(|_| "gantry lock poisoned".to_owned())?;
        Ok(serde_json::json!({ "nozzle": req.nozzle, "gantry_xy_mm": [x, y] }))
    }

    /// `POST /api/calibration/set-cam-center` — record the gantry XY where a
    /// nozzle sits over the `BottomComponent` camera.
    ///
    /// Requires the armed session and XY limits (the point must lie inside
    /// them). The value is runtime state: it applies until restart; pass
    /// `--bottom-cam-x/--bottom-cam-y` for a durable station.
    ///
    /// # Errors
    /// Refuses unarmed sessions, an unconfigured XY envelope, non-finite
    /// values, or a point outside the limits.
    pub fn set_bottom_cam_center(
        &self,
        req: &SetCamCenterReq,
    ) -> Result<serde_json::Value, String> {
        let _op = self.require_armed_session()?;
        let ((xmin, xmax), (ymin, ymax)) = self.xy_limits_mm.ok_or_else(|| {
            "XY soft limits are not configured (pass --x-min/--x-max/--y-min/--y-max); refusing"
                .to_owned()
        })?;
        if !req.x_mm.is_finite()
            || !req.y_mm.is_finite()
            || req.x_mm < xmin
            || req.x_mm > xmax
            || req.y_mm < ymin
            || req.y_mm > ymax
        {
            return Err(format!(
                "camera centre ({:.3}, {:.3}) outside XY soft limits [{xmin}..{xmax}], [{ymin}..{ymax}]",
                req.x_mm, req.y_mm
            ));
        }
        {
            let mut station = self
                .bottom_cam_center_xy_mm
                .lock()
                .map_err(|_| "bottom-cam lock poisoned".to_owned())?;
            *station = Some((req.x_mm, req.y_mm));
        }
        Ok(serde_json::json!({
            "bottom_cam_xy_mm": [req.x_mm, req.y_mm],
            "note": "runtime value — applies until restart; pass --bottom-cam-x/--bottom-cam-y for a durable station",
        }))
    }

    /// `POST /api/camera/{cam}/autofocus` — Tenengrad sweep for one nozzle on
    /// one camera, persisting the resulting `focus_z_steps`.
    ///
    /// Motion is the established teach-depth path only: the sweep drives a
    /// [`RouterStepAxis`] (Code00 + `z,<pulses>,s` telemetry settle, soft
    /// limits `[deepest_safe_z_steps, 0]`), starts from a confirmed 102w
    /// retract, and retracts again afterwards. No new Z mechanism, no positive
    /// steps, no vision safety decision (Axiom A2: the sweep only scores
    /// sharpness; the bounds and the probe below are the safety).
    ///
    /// **Code00 probe (host truth test 3, automated):** before the sweep the
    /// axis is driven to −10 then −20 steps. `move_to_step_and_settle` waits
    /// for the absolute telemetry target, so if Code00 were relative the
    /// second move lands at −30, the wait times out, and the sweep is refused
    /// — the endpoint never moves on an unproven descend mechanism. A probe
    /// failure names test 3 explicitly.
    ///
    /// # Errors
    /// Refuses unarmed sessions, unknown cameras/nozzles, missing placement
    /// settings (no ceiling to bound the sweep), a sweep range outside
    /// `[deepest_safe_z_steps, 0]`, a probe failure, a sweep with no trusted
    /// peak, or a retract failure after the sweep.
    pub fn run_autofocus_sweep(
        &self,
        camera: &mut dyn PixelCamera,
        cam: CameraId,
        req: &AutofocusReq,
    ) -> Result<serde_json::Value, String> {
        let _op = self.require_armed_session()?;
        let nozzle =
            NozzleIndex::new(req.nozzle).ok_or_else(|| "nozzle out of 1..=12".to_owned())?;
        let deepest = {
            let db = self.db.lock().map_err(|_| "db lock poisoned".to_owned())?;
            resolve_placement_settings(&db, "", "")
                .map_err(|e| e.to_string())?
                .map(|s| s.deepest_safe_z_steps)
        }
        .ok_or_else(|| {
            "no placement settings saved — set deepest_safe_z_steps first \
             (Admin Teach → placement settings); autofocus refuses without a ceiling to bound the sweep"
                .to_owned()
        })?;
        if deepest >= 0 {
            return Err(format!(
                "stored deepest_safe_z_steps {deepest} is not a descent — refusing the sweep"
            ));
        }
        if deepest > -20 {
            return Err(format!(
                "deepest_safe_z_steps {deepest} is too shallow for the Code00 probe \
                 (needs <= -20 steps); set a deeper ceiling first"
            ));
        }
        if req.z_min_steps >= req.z_max_steps || req.z_max_steps > 0 || req.z_min_steps < deepest {
            return Err(format!(
                "sweep range [{}, {}] must lie inside [{}, 0] with min < max",
                req.z_min_steps, req.z_max_steps, deepest
            ));
        }
        let coarse = req.coarse_step.unwrap_or(40);
        let fine = req.fine_step.unwrap_or(4);
        let frames = req.frames_to_average.unwrap_or(3);

        // Start retracted, then prove the descend mechanism before sweeping.
        self.ensure_z_retracted()?;
        let mut axis = RouterStepAxis::new(
            &self.router,
            nozzle,
            deepest,
            0,
            0,
            Z_SETTLE_TOL_STEPS,
            Duration::from_secs(30),
        )?;
        if let Err(e) =
            axis.move_to_step_and_settle(-10).and_then(|()| axis.move_to_step_and_settle(-20))
        {
            let _ = self.ensure_z_retracted();
            return Err(format!(
                "Code00 probe failed ({e}): the second move did not settle on its absolute \
                 target — Code00 may be relative, not absolute (host truth test 3: two 00-50A \
                 on :2000, read :6666). Autofocus refuses until that test settles it."
            ));
        }
        self.ensure_z_retracted()?;

        let cfg = AutofocusConfig {
            z_min_steps: req.z_min_steps,
            z_max_steps: req.z_max_steps,
            coarse_step: coarse,
            fine_step: fine,
            roi: None,
            frames_to_average: frames,
            discard_stale_frames: 1,
            min_contrast_ratio: 1.25,
            min_mean_intensity: 8.0,
            max_mean_intensity: 247.0,
        };
        let origin = Instant::now();
        let result = run_autofocus(camera, &mut axis, &self.cancel, &cfg, move || {
            TimePoint::from_nanos(u64::try_from(origin.elapsed().as_nanos()).unwrap_or(u64::MAX))
        })
        .map_err(|e| format!("autofocus sweep failed: {e:?}"))?;

        // The sweep ends with the nozzle down at the peak: retract first, and say
        // so plainly if the retract fails — the focus is measured, the nozzle is not safe.
        if let Err(e) = self.ensure_z_retracted() {
            return Err(format!(
                "autofocus found best_z_steps {} (score {:.1}) but the 102w retract failed: {e} \
                 — nozzle may still be down",
                result.best_z_steps, result.best_score
            ));
        }

        // Persist the taught focus (merge with the stored row so exposure/gain survive).
        let context = format!("nozzle:{}", req.nozzle);
        let mut settings = {
            let store =
                self.bank_store.lock().map_err(|_| "bank store lock poisoned".to_owned())?;
            store.load_camera_settings(cam, &context)?
        };
        match settings.as_mut() {
            Some(s) => {
                s.focus_z_steps = result.best_z_steps;
                s.last_focus_score = result.best_score;
                s.calibrated_by = "autofocus".to_owned();
                s.updated_at_unix_ms = now_unix_ms();
            }
            None => {
                settings = Some(CameraSettings {
                    camera_id: camera_db_key(cam).to_owned(),
                    context_id: context,
                    exposure_us: 4000.0,
                    gain_db: 0.0,
                    focus_z_steps: result.best_z_steps,
                    led_on: true,
                    last_focus_score: result.best_score,
                    updated_at_unix_ms: now_unix_ms(),
                    calibrated_by: "autofocus".to_owned(),
                });
            }
        }
        {
            let mut store =
                self.bank_store.lock().map_err(|_| "bank store lock poisoned".to_owned())?;
            store.save_camera_settings(&settings.expect("set above"))?;
        }
        Ok(serde_json::json!({
            "nozzle": req.nozzle,
            "camera": camera_db_key(cam),
            "best_z_steps": result.best_z_steps,
            "best_z_substep": result.best_z_substep,
            "best_score": result.best_score,
            "contrast_ratio": result.contrast_ratio,
            "samples_taken": result.samples_taken,
            "persisted": true,
        }))
    }
}

fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv4Addr;
    use std::sync::atomic::{AtomicU64, Ordering};

    use smt_contract::feeder_bank::InvalidationReason;
    use smt_link::topology::MachineTopology;
    use smt_link::udp::MachineLink;
    use smt_vision::admin_store::{
        load_camera_affine_calibration, migrate_to_v3, save_top_nozzle_offset, OffsetMethod,
        TopCamNozzleOffset,
    };
    use smt_vision::camera::CameraError;

    static STORE_COUNTER: AtomicU64 = AtomicU64::new(0);

    /// Serialises tests that bind the fixed local `:6666` status port
    /// (`MachineLink::connect`): parallel tests would collide with
    /// `AddrInUse`. The guard is held for the whole test, because the link
    /// lives that long. It only serialises within this test binary — cargo
    /// runs binaries in parallel, so another binary (e.g. smt-link's
    /// topology tests) may hold `:6666` at the same time; `test_state`
    /// retries briefly on `AddrInUse` instead of panicking.
    static LINK_LOCK: Mutex<()> = Mutex::new(());

    /// A throwaway store file (unique per call; the caller removes it after the test).
    fn temp_store_path() -> std::path::PathBuf {
        let n = STORE_COUNTER.fetch_add(1, Ordering::SeqCst);
        std::env::temp_dir().join(format!("admin_api_test_{}_{n}.db", std::process::id()))
    }

    fn remove_store_files(path: &std::path::Path) {
        for suffix in ["", "-wal", "-shm"] {
            let p = std::path::PathBuf::from(format!("{}{suffix}", path.display()));
            let _ = std::fs::remove_file(p);
        }
    }

    /// Build a test [`AdminState`] on the loopback link with no XY limits and
    /// no bottom station (motion refusals happen before any send). Returns the
    /// store path for cleanup and the `:6666` link guard, which the caller
    /// must keep alive for the whole test.
    fn test_state() -> (AdminState, std::path::PathBuf, std::sync::MutexGuard<'static, ()>) {
        let link_guard = LINK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // Another test binary (e.g. smt-link's topology tests) may hold the
        // fixed `:6666` status port right now — cargo runs binaries in
        // parallel and LINK_LOCK only serialises within this process. Retry
        // briefly on AddrInUse instead of panicking on the transient clash;
        // any other error is a real failure.
        let mut link = None;
        for _ in 0..40 {
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(l) => {
                    link = Some(l);
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                    std::thread::sleep(Duration::from_millis(50));
                }
                Err(e) => panic!("loopback link connects: {e}"),
            }
        }
        let link = link.expect("loopback link connects (port 6666 stayed busy)");
        let router = Arc::new(
            MachineRouter::new(MachineTopology::TwoBoardVendorGantry, Arc::new(link), None)
                .expect("router builds"),
        );
        let store_path = temp_store_path();
        let bank_store = BankStore::open(&store_path).expect("test store opens");
        let bank = bank_store.load_bank().expect("empty bank loads");
        let db = Connection::open_in_memory().expect("in-memory db opens");
        (
            AdminState {
                router,
                cancel: CancelToken::new(),
                feeders: Mutex::new(bank),
                bank_store: Mutex::new(bank_store),
                db: Mutex::new(db),
                session: Mutex::new(None),
                top_affine: Mutex::new(None),
                bottom_affine: Mutex::new(None),
                gantry_xy_mm: Mutex::new((0.0, 0.0)),
                z_retracted: Mutex::new(false),
                active_board_alignment: Mutex::new(None),
                xy_limits_mm: None,
                bottom_cam_center_xy_mm: Mutex::new(None),
                max_single_nudge_mm: 0.50,
            },
            store_path,
            link_guard,
        )
    }

    fn arm(state: &AdminState) {
        state
            .arm_session(&ArmSessionReq {
                operator_id: "test-op".to_owned(),
                acknowledged_safety_residuals: true,
            })
            .expect("arm succeeds");
    }

    /// Create the v3 tables in the test DB and store a validated offset for
    /// head 1, so dry-hover tests get past the offset gate to the behaviour
    /// under test.
    fn seed_validated_offset(state: &AdminState) {
        let mut db = state.db.lock().unwrap();
        migrate_to_v3(&mut db).unwrap();
        save_top_nozzle_offset(
            &mut db,
            &TopCamNozzleOffset {
                head_id: 1,
                dx_mm: 20.0,
                dy_mm: -5.0,
                method: OffsetMethod::StampVerified,
                residual_um: 5.0,
                validated: true,
                updated_at_unix_ms: 0,
                calibrated_by: "test".to_owned(),
            },
        )
        .unwrap();
    }

    #[test]
    fn arm_session_requires_explicit_safety_acknowledgement() {
        let (state, path, _link_guard) = test_state();
        let err = state
            .arm_session(&ArmSessionReq {
                operator_id: "op".to_owned(),
                acknowledged_safety_residuals: false,
            })
            .unwrap_err();
        assert!(err.contains("acknowledge"), "{err}");
        let err = state
            .arm_session(&ArmSessionReq {
                operator_id: "   ".to_owned(),
                acknowledged_safety_residuals: true,
            })
            .unwrap_err();
        assert!(err.contains("operator_id"), "{err}");
        arm(&state);
        // A second arm replaces the session (re-arm is always allowed).
        arm(&state);
        assert!(state.require_armed_session().is_ok());
        remove_store_files(&path);
    }

    #[test]
    fn session_expires_after_idle_deadman_and_clears() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut sess = state.session.lock().unwrap();
            if let Some(s) = sess.as_mut() {
                s.last_activity = Instant::now() - Duration::from_secs(16 * 60);
            }
        }
        let err = state.require_armed_session().unwrap_err();
        assert!(err.contains("expired"), "{err}");
        // The expired session is cleared, not left half-alive.
        assert!(state.require_armed_session().is_err());
        remove_store_files(&path);
    }

    #[test]
    fn jog_z_refuses_positive_ceiling_before_any_motion() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        let err = state
            .handle_jog(&JogReq {
                axis: "z".to_owned(),
                delta: -20.0,
                head_id: Some(1),
                deepest_safe_z_steps: Some(60),
                current_z_steps: Some(0),
            })
            .unwrap_err();
        assert!(err.contains("must be <= 0"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn jog_z_refuses_target_outside_the_two_sided_band() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        // Past the deepest bound.
        let err = state
            .handle_jog(&JogReq {
                axis: "z".to_owned(),
                delta: -100.0,
                head_id: Some(1),
                deepest_safe_z_steps: Some(-60),
                current_z_steps: Some(0),
            })
            .unwrap_err();
        assert!(err.contains("outside safe band"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn jog_z_refuses_positive_step_raise_until_code00_is_proven() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        // Positive target from home: refused by the Code00 guard before the
        // band check — a positive step is a raise, and relative/absolute is
        // unproven.
        let err = state
            .handle_jog(&JogReq {
                axis: "z".to_owned(),
                delta: 50.0,
                head_id: Some(1),
                deepest_safe_z_steps: Some(-60),
                current_z_steps: Some(0),
            })
            .unwrap_err();
        assert!(err.contains("positive-step"), "{err}");
        // A raise from below home that lands inside the band is refused too:
        // it is still a positive step while Code00 is unproven.
        let err = state
            .handle_jog(&JogReq {
                axis: "z".to_owned(),
                delta: 50.0,
                head_id: Some(1),
                deepest_safe_z_steps: Some(-60),
                current_z_steps: Some(-100),
            })
            .unwrap_err();
        assert!(err.contains("positive-step"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn xy_motion_refuses_without_configured_limits() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        let err = state
            .handle_jog(&JogReq {
                axis: "x".to_owned(),
                delta: 1.0,
                head_id: None,
                deepest_safe_z_steps: None,
                current_z_steps: None,
            })
            .unwrap_err();
        assert!(err.contains("not configured"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn dry_hover_refuses_unknown_slot_before_any_motion() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        seed_validated_offset(&state);
        let err = state
            .handle_dry_hover(99, &DryHoverReq { head_id: 1, clearance_steps: None })
            .unwrap_err();
        assert!(err.contains("unknown feeder slot"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn dry_hover_height_is_clamped_to_safe_z() {
        assert_eq!(AdminState::hover_z_steps(-600, 100), (-500, false));
        assert_eq!(AdminState::hover_z_steps(-600, 600), (0, false));
        // Clearance larger than the taught depth: stays at safe Z, flagged.
        assert_eq!(AdminState::hover_z_steps(-600, 700), (0, true));
        assert_eq!(AdminState::hover_z_steps(-600, 0), (-600, false));
    }

    #[test]
    fn dry_hover_refuses_negative_clearance() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        let err = state
            .handle_dry_hover(16, &DryHoverReq { head_id: 1, clearance_steps: Some(-50) })
            .unwrap_err();
        assert!(err.contains("must be >= 0"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn dry_hover_refuses_unvalidated_nozzle_offset() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
            save_top_nozzle_offset(
                &mut db,
                &TopCamNozzleOffset {
                    head_id: 1,
                    dx_mm: 0.0,
                    dy_mm: 0.0,
                    method: OffsetMethod::DerivedFromBottom,
                    residual_um: 0.0,
                    validated: false,
                    updated_at_unix_ms: 0,
                    calibrated_by: "test".to_owned(),
                },
            )
            .unwrap();
        }
        let err = state
            .handle_dry_hover(16, &DryHoverReq { head_id: 1, clearance_steps: None })
            .unwrap_err();
        assert!(err.contains("not stamp-verified"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn dry_hover_refuses_invalidated_slot() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        seed_validated_offset(&state);
        {
            let mut bank = state.feeders.lock().unwrap();
            bank.upsert(FeederSlotState {
                slot: 16,
                feeder_serial: None,
                loaded_part: Some("C0201/0.1uf".to_owned()),
                legacy_seed_xy_mm: Some((-436.15, -402.73)),
                calibration: FeederCalibration::Invalidated {
                    reason: InvalidationReason::FeederReplaced,
                    last_x_mm: -436.15,
                    last_y_mm: -402.73,
                    at_unix_millis: 0,
                },
                consecutive_failures: 0,
                max_consecutive_failures: 3,
            });
        }
        let err = state
            .handle_dry_hover(16, &DryHoverReq { head_id: 1, clearance_steps: None })
            .unwrap_err();
        assert!(err.contains("invalidated"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn retract_is_skipped_when_z_is_already_known_up() {
        let (state, path, _link_guard) = test_state();
        *state.z_retracted.lock().unwrap() = true;
        // No UDP send happens: on this VM a send would fail with EPERM, so
        // success here proves the 102w round-trip was skipped.
        assert!(state.ensure_z_retracted().is_ok());
        assert!(*state.z_retracted.lock().unwrap());
        remove_store_files(&path);
    }

    #[test]
    fn a_failed_z_descend_clears_the_retracted_flag() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        *state.z_retracted.lock().unwrap() = true;
        // The descend send fails on this VM (EPERM) — fast here; where sends
        // work it fails at the settle timeout instead. Either way the flag
        // must clear: a Z move was attempted, so "known up" no longer holds.
        let _ = state.handle_jog(&JogReq {
            axis: "z".to_owned(),
            delta: -10.0,
            head_id: Some(1),
            deepest_safe_z_steps: Some(-600),
            current_z_steps: Some(0),
        });
        assert!(!*state.z_retracted.lock().unwrap());
        remove_store_files(&path);
    }

    #[test]
    fn part_release_refuses_without_an_armed_session() {
        let (state, path, _link_guard) = test_state();
        // NOT armed.
        let err = state
            .handle_part_release(&PartReleaseReq { head_id: 1, park_xy_mm: Some((0.0, 0.0)) })
            .unwrap_err();
        assert!(err.contains("not armed"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn stop_all_disarms_the_session() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        let _report = state.stop_all();
        assert!(state.require_armed_session().is_err());
        remove_store_files(&path);
    }

    #[test]
    fn save_nine_point_samples_fits_and_loads_into_memory() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        // A 3x3 grid around (-200, -150) mm, exact affine a = e = 0.016 with
        // centre (1536, 1024) px: machine = 0.016 * pixel - 224.576 / -166.384.
        let mut samples = Vec::new();
        for mx in [-201.0, -200.0, -199.0] {
            for my in [-151.0, -150.0, -149.0] {
                samples.push(NinePointSampleDto {
                    machine_x_mm: mx,
                    machine_y_mm: my,
                    pixel_u: (mx + 224.576) / 0.016,
                    pixel_v: (my + 166.384) / 0.016,
                });
            }
        }
        let saved = state
            .handle_save_nine_point(
                "top",
                &NinePointSaveReq {
                    optical_center_px: (1536.0, 1024.0),
                    bound_mm: 0.05,
                    samples: Some(samples),
                    fit: None,
                },
            )
            .expect("exact grid fits within 0.05 mm");
        assert!(saved.validated);
        assert!(saved.max_residual_mm < 1e-6, "residual: {}", saved.max_residual_mm);
        assert!((saved.fit.a - 0.016).abs() < 1e-6);
        assert!((saved.fit.e - 0.016).abs() < 1e-6);
        // Loaded into memory immediately: click-to-center no longer refuses
        // on a missing affine.
        assert!(state.top_affine.lock().unwrap().is_some());
        // And persisted: a fresh load from the store returns the same row.
        let db = state.db.lock().unwrap();
        let loaded = load_camera_affine_calibration(&db, "top").unwrap().expect("saved row");
        assert_eq!(loaded, saved);
        drop(db);
        remove_store_files(&path);
    }

    #[test]
    fn save_nine_point_ready_fit_over_bound_is_recorded_but_not_loaded() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        let saved = state
            .handle_save_nine_point(
                "bottom",
                &NinePointSaveReq {
                    optical_center_px: (640.0, 480.0),
                    bound_mm: 0.05,
                    samples: None,
                    fit: Some(ReadyFitDto {
                        a: 0.016,
                        b: 0.0,
                        c: 0.0,
                        d: 0.0,
                        e: 0.016,
                        f: 0.0,
                        max_residual_mm: 0.5,
                    }),
                },
            )
            .expect("over-bound ready fit is recorded, not refused");
        assert!(!saved.validated);
        assert_eq!(saved.max_residual_mm, 0.5);
        // Recorded in the store, but loads as absent in memory.
        assert!(state.bottom_affine.lock().unwrap().is_none());
        let db = state.db.lock().unwrap();
        let loaded = load_camera_affine_calibration(&db, "bottom").unwrap().expect("saved row");
        assert_eq!(loaded, saved);
        drop(db);
        remove_store_files(&path);
    }

    #[test]
    fn save_nine_point_refuses_bad_requests() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        let req = NinePointSaveReq {
            optical_center_px: (1536.0, 1024.0),
            bound_mm: 0.05,
            samples: None,
            fit: None,
        };
        assert!(state.handle_save_nine_point("top", &req).unwrap_err().contains("exactly one of"));
        let err = state.handle_save_nine_point("side", &req).unwrap_err();
        assert!(err.contains("unknown camera"), "{err}");
        // Eight samples, not nine.
        let samples: Vec<NinePointSampleDto> = (0..8)
            .map(|i| NinePointSampleDto {
                machine_x_mm: f64::from(i),
                machine_y_mm: 0.0,
                pixel_u: f64::from(i),
                pixel_v: 0.0,
            })
            .collect();
        let err = state
            .handle_save_nine_point("top", &NinePointSaveReq { samples: Some(samples), ..req })
            .unwrap_err();
        assert!(err.contains("exactly 9 samples"), "{err}");
        remove_store_files(&path);
    }

    /// A `PixelCamera` that always returns the same synthetic frame. The autofocus
    /// sweep would score it identically at every Z stop (flat contrast → no
    /// trusted peak), so it only exercises the refusal paths below; the live sweep
    /// is host-gated.
    struct StillCamera {
        frame: GrayFrame,
    }

    impl StillCamera {
        fn new() -> Self {
            let mut pixels = vec![128u8; 32 * 32];
            for y in 12..20 {
                for x in 12..20 {
                    pixels[y * 32 + x] = 240;
                }
            }
            let handle = smt_vision::camera::FrameHandle {
                camera: CameraId::BottomComponent,
                frame_id: 1,
                triggered_at: TimePoint::from_nanos(0),
                ready_at: TimePoint::from_nanos(0),
                width_px: 32,
                height_px: 32,
            };
            Self { frame: GrayFrame::new(handle, pixels).expect("32x32 frame builds") }
        }
    }

    impl PixelCamera for StillCamera {
        fn id(&self) -> CameraId {
            CameraId::BottomComponent
        }

        fn set_exposure_us(&mut self, _exposure_us: f64) -> Result<(), CameraError> {
            Err(CameraError::Sdk("test camera has no exposure".to_owned()))
        }

        fn set_gain_db(&mut self, _gain_db: f64) -> Result<(), CameraError> {
            Err(CameraError::Sdk("test camera has no gain".to_owned()))
        }

        fn grab_fresh_frame(
            &mut self,
            _discard_stale: usize,
            _now: TimePoint,
        ) -> Result<GrayFrame, CameraError> {
            Ok(self.frame.clone())
        }
    }

    /// Placement settings whose resolved place target (`surface + thickness`)
    /// lies inside `[deepest, 0]`, so the save itself passes and the test under
    /// test reaches the autofocus validation.
    fn placement_settings_with_deepest(
        deepest: i64,
        surface: i64,
        thickness: i64,
    ) -> PlacementSettings {
        PlacementSettings {
            scope_key: "board:default".to_owned(),
            pcb_surface_z_steps: surface,
            part_thickness_steps: thickness,
            deepest_safe_z_steps: deepest,
            place_dwell_ms: 30,
            blow_enabled: true,
            blow_time_ms: 20,
            trim_x_mm: 0.0,
            trim_y_mm: 0.0,
            trim_angle_deg: 0.0,
            updated_at_unix_ms: 0,
            calibrated_by: "test".to_owned(),
        }
    }

    fn autofocus_req(z_min: i64, z_max: i64) -> AutofocusReq {
        AutofocusReq {
            nozzle: 1,
            z_min_steps: z_min,
            z_max_steps: z_max,
            coarse_step: None,
            fine_step: None,
            frames_to_average: None,
        }
    }

    #[test]
    fn calibration_matrix_reports_not_taught_on_a_fresh_store() {
        let (state, path, _link_guard) = test_state();
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        let m = state.calibration_matrix().expect("matrix builds");
        assert!(m["nozzles"]["1"]["focus_z_steps"].is_null(), "{m}");
        assert!(m["nozzles"]["12"]["focus_z_steps"].is_null(), "{m}");
        assert!(m["nine_point"]["top"].is_null(), "{m}");
        assert!(m["nine_point"]["bottom"].is_null(), "{m}");
        assert!(m["deepest_safe_z_steps"].is_null(), "{m}");
        assert!(m["bottom_cam_xy_mm"].is_null(), "{m}");
        assert!(m["feeders"].as_object().expect("feeders map").is_empty(), "{m}");
        remove_store_files(&path);
    }

    #[test]
    fn calibration_save_round_trips_and_refuses_positive_focus() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        let req: CalibrationSaveReq = serde_json::from_value(serde_json::json!({
            "nozzles": {
                "1": { "focus_z_steps": 600 },
                "2": { "focus_z_steps": -600 },
                "13": { "focus_z_steps": -600 },
            },
        }))
        .expect("req parses");
        let out = state.save_calibration_focus(&req).expect("save runs");
        assert_eq!(out["saved"], serde_json::json!([2]), "{out}");
        assert!(out["refused"]["1"].as_str().unwrap().contains("positive"), "{out}");
        assert!(out["refused"]["13"].as_str().unwrap().contains("unknown nozzle"), "{out}");
        let m = state.calibration_matrix().expect("matrix builds");
        assert_eq!(m["nozzles"]["2"]["focus_z_steps"], serde_json::json!(-600), "{m}");
        assert_eq!(
            m["nozzles"]["2"]["focus_calibrated_by"],
            serde_json::json!("operator:test-op"),
            "{m}"
        );
        assert!(m["nozzles"]["1"]["focus_z_steps"].is_null(), "{m}");
        remove_store_files(&path);
    }

    #[test]
    fn calibration_matrix_shows_invalidated_slot() {
        let (state, path, _link_guard) = test_state();
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        {
            let mut bank = state.feeders.lock().unwrap();
            bank.upsert(FeederSlotState {
                slot: 16,
                feeder_serial: None,
                loaded_part: Some("C0201/0.1uf".to_owned()),
                legacy_seed_xy_mm: Some((-436.15, -402.73)),
                calibration: FeederCalibration::Invalidated {
                    reason: InvalidationReason::FeederReplaced,
                    last_x_mm: -436.15,
                    last_y_mm: -402.73,
                    at_unix_millis: 0,
                },
                consecutive_failures: 0,
                max_consecutive_failures: 3,
            });
        }
        let m = state.calibration_matrix().expect("matrix builds");
        assert_eq!(m["feeders"]["16"]["state"], serde_json::json!("Invalidated"), "{m}");
        assert!(m["feeders"]["16"]["reason"].as_str().unwrap().contains("FeederReplaced"), "{m}");
        remove_store_files(&path);
    }

    #[test]
    fn move_to_bottom_cam_refuses_without_station() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        let err = state.move_nozzle_to_bottom_cam(&MoveToBottomCamReq { nozzle: 1 }).unwrap_err();
        assert!(err.contains("not configured"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn set_cam_center_stores_runtime_station_and_enforces_limits() {
        let (mut state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        state.xy_limits_mm = Some(((-500.0, 500.0), (-500.0, 500.0)));
        let err =
            state.set_bottom_cam_center(&SetCamCenterReq { x_mm: 600.0, y_mm: 20.0 }).unwrap_err();
        assert!(err.contains("outside"), "{err}");
        let out = state
            .set_bottom_cam_center(&SetCamCenterReq { x_mm: 10.0, y_mm: 20.0 })
            .expect("in-limits station stores");
        assert_eq!(out["bottom_cam_xy_mm"], serde_json::json!([10.0, 20.0]), "{out}");
        let m = state.calibration_matrix().expect("matrix builds");
        assert_eq!(m["bottom_cam_xy_mm"], serde_json::json!([10.0, 20.0]), "{m}");
        remove_store_files(&path);
    }

    #[test]
    fn autofocus_refuses_unarmed_session() {
        let (state, path, _link_guard) = test_state();
        let mut cam = StillCamera::new();
        let err = state
            .run_autofocus_sweep(&mut cam, CameraId::BottomComponent, &autofocus_req(-800, -400))
            .unwrap_err();
        assert!(err.contains("not armed"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn autofocus_refuses_without_placement_settings() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        let mut cam = StillCamera::new();
        let err = state
            .run_autofocus_sweep(&mut cam, CameraId::BottomComponent, &autofocus_req(-800, -400))
            .unwrap_err();
        assert!(err.contains("no placement settings"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn autofocus_refuses_range_outside_ceiling() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        state
            .handle_save_placement_settings(placement_settings_with_deepest(-60, -50, 10))
            .expect("settings save");
        let mut cam = StillCamera::new();
        let err = state
            .run_autofocus_sweep(&mut cam, CameraId::BottomComponent, &autofocus_req(-100, 0))
            .unwrap_err();
        assert!(err.contains("must lie inside"), "{err}");
        remove_store_files(&path);
    }

    #[test]
    fn autofocus_refuses_shallow_ceiling_before_probe() {
        let (state, path, _link_guard) = test_state();
        arm(&state);
        {
            let mut db = state.db.lock().unwrap();
            migrate_to_v3(&mut db).unwrap();
        }
        state
            .handle_save_placement_settings(placement_settings_with_deepest(-10, -8, 0))
            .expect("settings save");
        let mut cam = StillCamera::new();
        let err = state
            .run_autofocus_sweep(&mut cam, CameraId::BottomComponent, &autofocus_req(-10, 0))
            .unwrap_err();
        assert!(err.contains("too shallow"), "{err}");
        remove_store_files(&path);
    }
}
