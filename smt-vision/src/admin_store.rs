//! SQLite schema v3 extensions for Admin Teach & Verify:
//! - `top_cam_nozzle_offsets` (TopMark optical axis -> Nozzle 1..12 mechanical axis)
//! - `placement_settings` (per-board / per-package / per-refdes Z depth, dwell, blow, XY/theta trim)
//! - `board_fiducial_runs` (recorded board alignments and residuals)
//! - `camera_affine_calibration` (persisted nine-point affine fits, one row per camera)
//!
//! # ⚠ Standing safety residuals
//!
//! Neither STM32 board enforces travel limits (`NoControllerSideTravelLimit`), the Z scale
//! in mm is unvalidated (`CLAUDE.md`), and the hardware E-stop is single-channel,
//! unmonitored, unguarded, and requires a person's hand. All Z place depths are therefore
//! stored in **negative motor steps** (`0` = top/home, negative = down) and gated by the
//! two-sided bound `deepest_safe_z_steps <= target <= 0` with `deepest_safe_z_steps <= 0`.
//!
//! Callers must run the v2 migration first: [`migrate_to_v3`] assumes the feeder tables
//! exist and only adds the v3 tables. [`SettingsRepository::open`] (settings.rs) does
//! this in order (v1 -> v2 -> v3).

#![cfg(feature = "sqlite-store")]

use crate::nine_point::AffineFit;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use smt_contract::feeder_bank::PickDepth;

/// Target SQLite `user_version` after applying Admin Teach tables.
pub const ADMIN_SCHEMA_VERSION: i32 = 3;

/// Provenance of a `TopMark -> Nozzle[i]` offset measurement.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OffsetMethod {
    /// Directly stamped on tape/paste and imaged by `TopMark` (authoritative).
    StampVerified,
    /// Derived from `StampVerified` head 1 plus `BottomComponent` inter-nozzle spacing.
    /// Provisional until confirmed by a stamp check on this head (Axiom A6).
    DerivedFromBottom,
}

impl OffsetMethod {
    /// Stable SQLite string representation.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::StampVerified => "stamp_verified",
            Self::DerivedFromBottom => "derived_from_bottom",
        }
    }

    /// Parse from SQLite string.
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "stamp_verified" => Some(Self::StampVerified),
            "derived_from_bottom" => Some(Self::DerivedFromBottom),
            _ => None,
        }
    }
}

/// Measured vector `G_nozzle_over_P - G_topcam_over_P` in machine millimetres.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TopCamNozzleOffset {
    /// 1-based head index (`1..=12`).
    pub head_id: u8,
    /// Machine X shift from `TopMark` centre to nozzle `head_id` centre, mm.
    pub dx_mm: f64,
    /// Machine Y shift from `TopMark` centre to nozzle `head_id` centre, mm.
    pub dy_mm: f64,
    /// How this offset was obtained.
    pub method: OffsetMethod,
    /// Measured verification residual after closed-loop stamp check, micrometres.
    pub residual_um: f64,
    /// Whether this offset is authoritative for placement/pick coordinate translation.
    pub validated: bool,
    /// UTC milliseconds of measurement.
    pub updated_at_unix_ms: i64,
    /// Operator or routine identifier.
    pub calibrated_by: String,
}

/// Persisted placement parameters scoped by `"board:default"`, `"pkg:<name>"`, or `"ref:<designator>"`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlacementSettings {
    /// Scope key (`"board:default"`, `"pkg:0402"`, `"ref:U4"`).
    pub scope_key: String,
    /// Taught PCB surface Z in **negative motor steps** (`<= 0`).
    pub pcb_surface_z_steps: i64,
    /// Component height adjustment in **positive motor steps** (raises stop height above PCB).
    pub part_thickness_steps: i64,
    /// Hard deepest Z bound in **negative motor steps** (`<= 0`). Any resolved Z more
    /// negative than this, or positive (`> 0`), is refused before motion.
    pub deepest_safe_z_steps: i64,
    /// Dwell time on solder paste before closing vacuum, milliseconds.
    pub place_dwell_ms: u64,
    /// Whether blow-off puff (`checkBox吹气`) is enabled after vacuum closes.
    pub blow_enabled: bool,
    /// Blow duration in milliseconds — **one value used in two places**: sent to `:2000`
    /// via `10<t>Q` AND used as the host sleep inside `00<n+12>k -> sleep -> 00<n+12>q`.
    pub blow_time_ms: u64,
    /// Fine X trim added to CAD target, mm.
    pub trim_x_mm: f64,
    /// Fine Y trim added to CAD target, mm.
    pub trim_y_mm: f64,
    /// Fine rotation trim added to CAD target, degrees.
    pub trim_angle_deg: f64,
    /// UTC milliseconds of last edit.
    pub updated_at_unix_ms: i64,
    /// Operator identifier.
    pub calibrated_by: String,
}

/// Validation errors for [`PlacementSettings`].
#[derive(Debug, Clone, PartialEq)]
pub enum PlacementSettingsError {
    /// `deepest_safe_z_steps` was positive (missing minus sign for `descend_sign = -1`).
    PositiveSafeDepth(i64),
    /// `pcb_surface_z_steps` was positive (missing minus sign).
    PositiveSurfaceDepth(i64),
    /// `part_thickness_steps` was negative (thickness must raise stop height toward 0).
    NegativePartThickness(i64),
    /// Resolved target Z fell outside `[deepest_safe_z_steps, 0]`.
    ResolvedZOutOfSafeBand {
        /// Computed step target.
        target_steps: i64,
        /// Deepest allowed step (`<= 0`).
        deepest_safe_z_steps: i64,
    },
    /// Non-finite trim value.
    NonFiniteTrim,
    /// Blow time outside safe pneumatic envelope (`0..=250 ms`).
    BlowTimeOutOfRange(u64),
}

impl PlacementSettings {
    /// Validate invariants and compute exact Z motor step for `head_trim_steps`
    /// under `descend_sign = -1` (two-sided bound `deepest_safe_z_steps <= target <= 0`).
    ///
    /// The bound itself is the shared [`PickDepth`] predicate, so the ceiling
    /// can never drift apart from the feeder-bank ceiling that guards picks.
    ///
    /// # Errors
    /// [`PlacementSettingsError`] if any sign or bound is violated.
    pub fn resolve_place_z_steps(
        &self,
        head_trim_steps: i64,
    ) -> Result<i64, PlacementSettingsError> {
        if !PickDepth::ceiling_is_valid(self.deepest_safe_z_steps, -1) {
            return Err(PlacementSettingsError::PositiveSafeDepth(self.deepest_safe_z_steps));
        }
        if self.pcb_surface_z_steps > 0 {
            return Err(PlacementSettingsError::PositiveSurfaceDepth(self.pcb_surface_z_steps));
        }
        if self.part_thickness_steps < 0 {
            return Err(PlacementSettingsError::NegativePartThickness(self.part_thickness_steps));
        }
        if !self.trim_x_mm.is_finite()
            || !self.trim_y_mm.is_finite()
            || !self.trim_angle_deg.is_finite()
        {
            return Err(PlacementSettingsError::NonFiniteTrim);
        }
        if self.blow_time_ms > 250 {
            return Err(PlacementSettingsError::BlowTimeOutOfRange(self.blow_time_ms));
        }

        // Since descent is negative, thicker part (+steps) stops higher (closer to 0).
        let target = self
            .pcb_surface_z_steps
            .checked_add(self.part_thickness_steps)
            .and_then(|v| v.checked_add(head_trim_steps))
            .ok_or(PlacementSettingsError::ResolvedZOutOfSafeBand {
                target_steps: i64::MIN,
                deepest_safe_z_steps: self.deepest_safe_z_steps,
            })?;

        if PickDepth::z_step_within_ceiling(target, self.deepest_safe_z_steps, -1) {
            Ok(target)
        } else {
            Err(PlacementSettingsError::ResolvedZOutOfSafeBand {
                target_steps: target,
                deepest_safe_z_steps: self.deepest_safe_z_steps,
            })
        }
    }
}

/// Recorded result of a live board fiducial alignment run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BoardFiducialRun {
    /// Board identifier or job filename.
    pub board_id: String,
    /// Alignment kind (`"rigid"`, `"translation_only"`, `"identity"`).
    pub kind: String,
    /// Board rotation in radians.
    pub rotation_rad: f64,
    /// Scale (`1.0` under `ScalePolicy::Fixed`).
    pub scale: f64,
    /// Translation X, mm.
    pub tx_mm: f64,
    /// Translation Y, mm.
    pub ty_mm: f64,
    /// Worst mark residual, micrometres.
    pub max_residual_um: f64,
    /// Whether this run passed all bounds and may drive placement.
    pub authoritative: bool,
    /// UTC milliseconds.
    pub created_at_unix_ms: i64,
    /// Operator identifier.
    pub operator_id: String,
}

/// Persisted `TopMark` (`"top"`) / `BottomComponent` (`"bottom"`) nine-point
/// affine calibration: the six [`AffineFit`] coefficients, the optical
/// centre in raw image pixels, and the worst residual of the accepted fit.
///
/// A row with `validated == false` is a record, not a calibration: it must
/// never be loaded into `AdminState` (the service auto-load filters on it),
/// so click-to-center / stamp / verify-pad / trial-place refuse honestly
/// until a validated fit is saved.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CameraAffineCalibration {
    /// `"top"` (`TopMark`) or `"bottom"` (`BottomComponent`).
    pub camera: String,
    /// The six affine coefficients: `x = a·u + b·v + c`, `y = d·u + e·v + f`.
    pub fit: AffineFit,
    /// Optical centre in raw image pixels `(u, v)`.
    pub optical_center_px: (f64, f64),
    /// Worst residual of the accepted fit, millimetres.
    pub max_residual_mm: f64,
    /// Whether this fit may drive motion (residual within the stated bound).
    pub validated: bool,
    /// UTC milliseconds of last save.
    pub updated_at_unix_ms: i64,
}

/// Upgrade an existing SQLite connection to schema `v3` idempotently.
///
/// Assumes the v2 migration (feeder tables) already ran; [`SettingsRepository::open`]
/// runs v1 -> v2 -> v3 in order, so a caller going through the repository never
/// has to think about this. The `camera_affine_calibration` table is created
/// unconditionally (idempotent) before the version guard, so a stray v3 file
/// gains it too.
///
/// # Errors
/// [`rusqlite::Error`] if DDL or pragma update fails.
pub fn migrate_to_v3(conn: &mut Connection) -> rusqlite::Result<()> {
    let ver: i32 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    // The nine-point table is created unconditionally (idempotent) rather
    // than inside the version guard below: v3 was written one commit ago
    // and never shipped, so extending v3 in place is safe — but a stray v3
    // file (e.g. created by a dev run) would skip the guarded batch and
    // miss the table. Verified 2026-11-30: no *.db file exists in the repo.
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS camera_affine_calibration (
            camera TEXT PRIMARY KEY CHECK (camera IN ('top', 'bottom')),
            a REAL NOT NULL,
            b REAL NOT NULL,
            c REAL NOT NULL,
            d REAL NOT NULL,
            e REAL NOT NULL,
            f REAL NOT NULL,
            center_u_px REAL NOT NULL,
            center_v_px REAL NOT NULL,
            max_residual_mm REAL NOT NULL CHECK (max_residual_mm >= 0),
            validated INTEGER NOT NULL,
            updated_at_unix_ms INTEGER NOT NULL
        );",
    )?;
    if ver >= ADMIN_SCHEMA_VERSION {
        return Ok(());
    }
    let tx = conn.transaction()?;
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS top_cam_nozzle_offsets (
            head_id INTEGER PRIMARY KEY CHECK (head_id BETWEEN 1 AND 12),
            dx_mm REAL NOT NULL,
            dy_mm REAL NOT NULL,
            method TEXT NOT NULL CHECK (method IN ('stamp_verified', 'derived_from_bottom')),
            residual_um REAL NOT NULL CHECK (residual_um >= 0),
            validated INTEGER NOT NULL,
            updated_at_unix_ms INTEGER NOT NULL,
            calibrated_by TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS top_cam_nozzle_offsets_audit (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            head_id INTEGER NOT NULL,
            dx_mm REAL NOT NULL,
            dy_mm REAL NOT NULL,
            method TEXT NOT NULL,
            residual_um REAL NOT NULL,
            validated INTEGER NOT NULL,
            calibrated_by TEXT NOT NULL,
            recorded_at_unix_ms INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS placement_settings (
            scope_key TEXT PRIMARY KEY,
            pcb_surface_z_steps INTEGER NOT NULL CHECK (pcb_surface_z_steps <= 0),
            part_thickness_steps INTEGER NOT NULL CHECK (part_thickness_steps >= 0),
            deepest_safe_z_steps INTEGER NOT NULL CHECK (deepest_safe_z_steps <= 0),
            place_dwell_ms INTEGER NOT NULL CHECK (place_dwell_ms >= 0),
            blow_enabled INTEGER NOT NULL,
            blow_time_ms INTEGER NOT NULL CHECK (blow_time_ms BETWEEN 0 AND 250),
            trim_x_mm REAL NOT NULL,
            trim_y_mm REAL NOT NULL,
            trim_angle_deg REAL NOT NULL,
            updated_at_unix_ms INTEGER NOT NULL,
            calibrated_by TEXT NOT NULL,
            CHECK (pcb_surface_z_steps >= deepest_safe_z_steps)
        );

        CREATE TABLE IF NOT EXISTS placement_settings_audit (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            scope_key TEXT NOT NULL,
            pcb_surface_z_steps INTEGER NOT NULL,
            part_thickness_steps INTEGER NOT NULL,
            deepest_safe_z_steps INTEGER NOT NULL,
            place_dwell_ms INTEGER NOT NULL,
            blow_enabled INTEGER NOT NULL,
            blow_time_ms INTEGER NOT NULL,
            trim_x_mm REAL NOT NULL,
            trim_y_mm REAL NOT NULL,
            trim_angle_deg REAL NOT NULL,
            calibrated_by TEXT NOT NULL,
            recorded_at_unix_ms INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS board_fiducial_runs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            board_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            rotation_rad REAL NOT NULL,
            scale REAL NOT NULL,
            tx_mm REAL NOT NULL,
            ty_mm REAL NOT NULL,
            max_residual_um REAL NOT NULL,
            authoritative INTEGER NOT NULL,
            created_at_unix_ms INTEGER NOT NULL,
            operator_id TEXT NOT NULL
        );",
    )?;
    tx.pragma_update(None, "user_version", ADMIN_SCHEMA_VERSION)?;
    tx.commit()?;
    Ok(())
}

/// Upsert a `TopMark`/`BottomComponent` nine-point affine fit.
///
/// An unvalidated row is stored (so the residual is recorded) but never
/// drives motion: [`load_camera_affine_calibration`] callers must filter on
/// `validated` (the service auto-load does).
///
/// # Errors
/// [`rusqlite::Error`] on SQLite failure.
pub fn save_camera_affine_calibration(
    conn: &mut Connection,
    c: &CameraAffineCalibration,
) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT INTO camera_affine_calibration
            (camera, a, b, c, d, e, f, center_u_px, center_v_px, max_residual_mm, validated, updated_at_unix_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
         ON CONFLICT(camera) DO UPDATE SET
            a = excluded.a, b = excluded.b, c = excluded.c,
            d = excluded.d, e = excluded.e, f = excluded.f,
            center_u_px = excluded.center_u_px, center_v_px = excluded.center_v_px,
            max_residual_mm = excluded.max_residual_mm,
            validated = excluded.validated,
            updated_at_unix_ms = excluded.updated_at_unix_ms",
        params![
            c.camera,
            c.fit.a,
            c.fit.b,
            c.fit.c,
            c.fit.d,
            c.fit.e,
            c.fit.f,
            c.optical_center_px.0,
            c.optical_center_px.1,
            c.max_residual_mm,
            c.validated as i64,
            c.updated_at_unix_ms,
        ],
    )?;
    Ok(())
}

/// Load the stored nine-point fit for one camera (`"top"` / `"bottom"`),
/// `None` when nothing was ever saved.
///
/// # Errors
/// [`rusqlite::Error`] on SQLite failure.
pub fn load_camera_affine_calibration(
    conn: &Connection,
    camera: &str,
) -> rusqlite::Result<Option<CameraAffineCalibration>> {
    conn.query_row(
        "SELECT camera, a, b, c, d, e, f, center_u_px, center_v_px, max_residual_mm, validated, updated_at_unix_ms
         FROM camera_affine_calibration WHERE camera = ?1",
        params![camera],
        |row| {
            Ok(CameraAffineCalibration {
                camera: row.get(0)?,
                fit: AffineFit {
                    a: row.get(1)?,
                    b: row.get(2)?,
                    c: row.get(3)?,
                    d: row.get(4)?,
                    e: row.get(5)?,
                    f: row.get(6)?,
                },
                optical_center_px: (row.get(7)?, row.get(8)?),
                max_residual_mm: row.get(9)?,
                validated: row.get::<_, i64>(10)? != 0,
                updated_at_unix_ms: row.get(11)?,
            })
        },
    )
    .optional()
}

/// Upsert one `TopMark -> Nozzle[head_id]` offset and append an audit entry atomically.
///
/// # Errors
/// [`rusqlite::Error`] on SQLite failure.
pub fn save_top_nozzle_offset(
    conn: &mut Connection,
    o: &TopCamNozzleOffset,
) -> rusqlite::Result<()> {
    let tx = conn.transaction()?;
    tx.execute(
        "INSERT INTO top_cam_nozzle_offsets (
            head_id, dx_mm, dy_mm, method, residual_um, validated,
            updated_at_unix_ms, calibrated_by
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(head_id) DO UPDATE SET
            dx_mm = excluded.dx_mm,
            dy_mm = excluded.dy_mm,
            method = excluded.method,
            residual_um = excluded.residual_um,
            validated = excluded.validated,
            updated_at_unix_ms = excluded.updated_at_unix_ms,
            calibrated_by = excluded.calibrated_by",
        params![
            i64::from(o.head_id),
            o.dx_mm,
            o.dy_mm,
            o.method.as_str(),
            o.residual_um,
            i32::from(o.validated),
            o.updated_at_unix_ms,
            o.calibrated_by,
        ],
    )?;
    tx.execute(
        "INSERT INTO top_cam_nozzle_offsets_audit (
            head_id, dx_mm, dy_mm, method, residual_um, validated,
            calibrated_by, recorded_at_unix_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        params![
            i64::from(o.head_id),
            o.dx_mm,
            o.dy_mm,
            o.method.as_str(),
            o.residual_um,
            i32::from(o.validated),
            o.calibrated_by,
            o.updated_at_unix_ms,
        ],
    )?;
    tx.commit()
}

/// Load a `TopMark -> Nozzle[head_id]` offset if present.
///
/// # Errors
/// [`rusqlite::Error`] on SQLite failure.
pub fn load_top_nozzle_offset(
    conn: &Connection,
    head_id: u8,
) -> rusqlite::Result<Option<TopCamNozzleOffset>> {
    conn.query_row(
        "SELECT head_id, dx_mm, dy_mm, method, residual_um, validated,
                updated_at_unix_ms, calibrated_by
         FROM top_cam_nozzle_offsets WHERE head_id = ?1",
        params![i64::from(head_id)],
        |row| {
            // The v3 DDL constrains `method` to the two known strings, so the
            // fallback below is unreachable-by-construction, not a guess.
            let method_raw: String = row.get(3)?;
            let method =
                OffsetMethod::parse(&method_raw).unwrap_or(OffsetMethod::DerivedFromBottom);
            let h_raw: i64 = row.get(0)?;
            Ok(TopCamNozzleOffset {
                head_id: u8::try_from(h_raw).unwrap_or(1),
                dx_mm: row.get(1)?,
                dy_mm: row.get(2)?,
                method,
                residual_um: row.get(4)?,
                validated: row.get::<_, i32>(5)? != 0,
                updated_at_unix_ms: row.get(6)?,
                calibrated_by: row.get(7)?,
            })
        },
    )
    .optional()
}

/// Persist validated [`PlacementSettings`] + audit row atomically.
///
/// # Errors
/// Returns `Err` if validation or SQLite transaction fails.
pub fn save_placement_settings(conn: &mut Connection, s: &PlacementSettings) -> Result<(), String> {
    s.resolve_place_z_steps(0).map_err(|e| format!("invalid placement settings: {e:?}"))?;

    let tx = conn.transaction().map_err(|e| e.to_string())?;
    tx.execute(
        "INSERT INTO placement_settings (
            scope_key, pcb_surface_z_steps, part_thickness_steps, deepest_safe_z_steps,
            place_dwell_ms, blow_enabled, blow_time_ms, trim_x_mm, trim_y_mm,
            trim_angle_deg, updated_at_unix_ms, calibrated_by
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
         ON CONFLICT(scope_key) DO UPDATE SET
            pcb_surface_z_steps = excluded.pcb_surface_z_steps,
            part_thickness_steps = excluded.part_thickness_steps,
            deepest_safe_z_steps = excluded.deepest_safe_z_steps,
            place_dwell_ms = excluded.place_dwell_ms,
            blow_enabled = excluded.blow_enabled,
            blow_time_ms = excluded.blow_time_ms,
            trim_x_mm = excluded.trim_x_mm,
            trim_y_mm = excluded.trim_y_mm,
            trim_angle_deg = excluded.trim_angle_deg,
            updated_at_unix_ms = excluded.updated_at_unix_ms,
            calibrated_by = excluded.calibrated_by",
        params![
            s.scope_key,
            s.pcb_surface_z_steps,
            s.part_thickness_steps,
            s.deepest_safe_z_steps,
            i64::try_from(s.place_dwell_ms).unwrap_or(i64::MAX),
            i32::from(s.blow_enabled),
            i64::try_from(s.blow_time_ms).unwrap_or(i64::MAX),
            s.trim_x_mm,
            s.trim_y_mm,
            s.trim_angle_deg,
            s.updated_at_unix_ms,
            s.calibrated_by,
        ],
    )
    .map_err(|e| e.to_string())?;

    tx.execute(
        "INSERT INTO placement_settings_audit (
            scope_key, pcb_surface_z_steps, part_thickness_steps, deepest_safe_z_steps,
            place_dwell_ms, blow_enabled, blow_time_ms, trim_x_mm, trim_y_mm,
            trim_angle_deg, calibrated_by, recorded_at_unix_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
        params![
            s.scope_key,
            s.pcb_surface_z_steps,
            s.part_thickness_steps,
            s.deepest_safe_z_steps,
            i64::try_from(s.place_dwell_ms).unwrap_or(i64::MAX),
            i32::from(s.blow_enabled),
            i64::try_from(s.blow_time_ms).unwrap_or(i64::MAX),
            s.trim_x_mm,
            s.trim_y_mm,
            s.trim_angle_deg,
            s.calibrated_by,
            s.updated_at_unix_ms,
        ],
    )
    .map_err(|e| e.to_string())?;

    tx.commit().map_err(|e| e.to_string())
}

/// Resolve hierarchical placement settings: `"ref:<refdes>"` -> `"pkg:<pkg>"` -> `"board:default"`.
///
/// # Errors
/// [`rusqlite::Error`] on SQLite failure.
pub fn resolve_placement_settings(
    conn: &Connection,
    refdes: &str,
    package: &str,
) -> rusqlite::Result<Option<PlacementSettings>> {
    let keys = [format!("ref:{refdes}"), format!("pkg:{package}"), "board:default".to_owned()];
    for key in keys {
        let found = conn
            .query_row(
                "SELECT scope_key, pcb_surface_z_steps, part_thickness_steps, deepest_safe_z_steps,
                        place_dwell_ms, blow_enabled, blow_time_ms, trim_x_mm, trim_y_mm,
                        trim_angle_deg, updated_at_unix_ms, calibrated_by
                 FROM placement_settings WHERE scope_key = ?1",
                params![key],
                |row| {
                    Ok(PlacementSettings {
                        scope_key: row.get(0)?,
                        pcb_surface_z_steps: row.get(1)?,
                        part_thickness_steps: row.get(2)?,
                        deepest_safe_z_steps: row.get(3)?,
                        place_dwell_ms: u64::try_from(row.get::<_, i64>(4)?.max(0)).unwrap_or(0),
                        blow_enabled: row.get::<_, i32>(5)? != 0,
                        blow_time_ms: u64::try_from(row.get::<_, i64>(6)?.max(0)).unwrap_or(0),
                        trim_x_mm: row.get(7)?,
                        trim_y_mm: row.get(8)?,
                        trim_angle_deg: row.get(9)?,
                        updated_at_unix_ms: row.get(10)?,
                        calibrated_by: row.get(11)?,
                    })
                },
            )
            .optional()?;
        if found.is_some() {
            return Ok(found);
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn settings_for(surface: i64, thickness: i64, deepest: i64) -> PlacementSettings {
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

    #[test]
    fn resolve_place_z_uses_the_two_sided_negative_band() {
        let s = settings_for(-1500, 40, -1700);
        // Surface -1500 + thickness 40 -> -1460, inside [-1700, 0].
        assert_eq!(s.resolve_place_z_steps(0), Ok(-1460));
        // A head trim pushing past the deepest bound is refused.
        assert!(s.resolve_place_z_steps(-300).is_err());
        // A positive target (trim above home) is refused even though it
        // passes the old one-sided `>= deepest` check.
        assert!(s.resolve_place_z_steps(2000).is_err());
        // A positive ceiling is refused outright (forgotten minus sign).
        assert!(settings_for(-1500, 40, 60).resolve_place_z_steps(0).is_err());
        // Target exactly 0 (home) is admitted.
        assert_eq!(settings_for(0, 0, -1700).resolve_place_z_steps(0), Ok(0));
    }

    #[test]
    fn migrate_to_v3_creates_tables_and_is_idempotent() {
        let mut conn = Connection::open_in_memory().unwrap();
        migrate_to_v3(&mut conn).unwrap();
        let ver: i32 = conn.pragma_query_value(None, "user_version", |r| r.get(0)).unwrap();
        assert_eq!(ver, ADMIN_SCHEMA_VERSION);
        // Second run is a no-op.
        migrate_to_v3(&mut conn).unwrap();
        let off = TopCamNozzleOffset {
            head_id: 1,
            dx_mm: 45.20,
            dy_mm: -12.40,
            method: OffsetMethod::StampVerified,
            residual_um: 12.5,
            validated: true,
            updated_at_unix_ms: 1_700_000_000_000,
            calibrated_by: "operator:test".to_owned(),
        };
        save_top_nozzle_offset(&mut conn, &off).unwrap();
        assert_eq!(load_top_nozzle_offset(&conn, 1).unwrap(), Some(off));
        assert_eq!(load_top_nozzle_offset(&conn, 2).unwrap(), None);
    }

    #[test]
    fn camera_affine_calibration_round_trip_through_sqlite() {
        let mut conn = Connection::open_in_memory().unwrap();
        migrate_to_v3(&mut conn).unwrap();
        assert_eq!(load_camera_affine_calibration(&conn, "top").unwrap(), None);
        let fit = AffineFit { a: 0.016, b: 0.0, c: -224.576, d: 0.0, e: 0.016, f: -166.384 };
        let cal = CameraAffineCalibration {
            camera: "top".to_owned(),
            fit,
            optical_center_px: (1536.0, 1024.0),
            max_residual_mm: 0.012,
            validated: true,
            updated_at_unix_ms: 1_700_000_000_000,
        };
        save_camera_affine_calibration(&mut conn, &cal).unwrap();
        assert_eq!(load_camera_affine_calibration(&conn, "top").unwrap(), Some(cal.clone()));
        // Overwrite with an unvalidated fit: the row is replaced, not duplicated.
        let mut unvalidated = cal.clone();
        unvalidated.max_residual_mm = 0.5;
        unvalidated.validated = false;
        save_camera_affine_calibration(&mut conn, &unvalidated).unwrap();
        assert_eq!(load_camera_affine_calibration(&conn, "top").unwrap(), Some(unvalidated));
        assert_eq!(load_camera_affine_calibration(&conn, "bottom").unwrap(), None);
    }

    #[test]
    fn placement_settings_round_trip_through_sqlite() {
        let mut conn = Connection::open_in_memory().unwrap();
        migrate_to_v3(&mut conn).unwrap();
        // Nothing stored yet: every scope misses.
        assert_eq!(resolve_placement_settings(&conn, "U4", "0402").unwrap(), None);
        // Board default resolves as the fallback for any ref/package.
        let s = settings_for(-1500, 40, -1700);
        save_placement_settings(&mut conn, &s).unwrap();
        let got = resolve_placement_settings(&conn, "U4", "0402").unwrap().unwrap();
        assert_eq!(got.scope_key, "board:default");
        assert_eq!(got.resolve_place_z_steps(0), Ok(-1460));
        // A package row wins over the board default.
        let mut s_pkg = settings_for(-1500, 40, -1700);
        s_pkg.scope_key = "pkg:0402".to_owned();
        save_placement_settings(&mut conn, &s_pkg).unwrap();
        let got = resolve_placement_settings(&conn, "U4", "0402").unwrap().unwrap();
        assert_eq!(got.scope_key, "pkg:0402");
        // A ref row wins over the package row.
        let mut s_ref = settings_for(-1400, 20, -1700);
        s_ref.scope_key = "ref:U4".to_owned();
        save_placement_settings(&mut conn, &s_ref).unwrap();
        let got = resolve_placement_settings(&conn, "U4", "0402").unwrap().unwrap();
        assert_eq!(got.scope_key, "ref:U4");
        assert_eq!(got.resolve_place_z_steps(0), Ok(-1380));
        // Another ref still falls back to the package row.
        let got = resolve_placement_settings(&conn, "R1", "0402").unwrap().unwrap();
        assert_eq!(got.scope_key, "pkg:0402");
    }
}
