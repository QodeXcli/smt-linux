//! Persistent SQLite camera/focus/LED profile store with in-memory read cache and audit log.
//!
//! Schema v2 adds the feeder-calibration tables (`feeder_calibration`,
//! `feeder_head_z_trim`, `feeder_calibration_audit`) — the authoritative live
//! state for [`smt_contract::feeder_bank::FeederBank`]. The v1 → v2 migration
//! only creates the new tables; camera settings are untouched.

#![cfg(feature = "sqlite-store")]

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::{Mutex, RwLock};
use std::time::Duration;

use crate::camera::CameraId;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use smt_contract::feeder_bank::{
    FeederBank, FeederCalibration, FeederSlotState, InvalidationReason, PickDepth,
};
use smt_contract::pneumatic::HeadId;

/// Current schema version: v1 camera settings, v2 feeder bank, v3 Admin Teach.
const SCHEMA_VERSION: i32 = 3;

/// Persisted optical settings for one `(camera, context_id)` pair (e.g. `nozzle:1`..`nozzle:12`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CameraSettings {
    /// Physical camera role (`top_mark` or `bottom_component`).
    pub camera_id: String,
    /// Scenario key, e.g. `"nozzle:1"`, `"fiducial:mark"`.
    pub context_id: String,
    /// Manual exposure time, microseconds.
    pub exposure_us: f64,
    /// Manual gain, dB.
    pub gain_db: f64,
    /// Optimal Z focus position in **motor steps** (matches `nozzle-calibration.json` and
    /// `smt_link::udp::encode_head`).
    pub focus_z_steps: i64,
    /// Whether the camera's hardware LED (`1025q/k` or `10190q/k`) is on.
    pub led_on: bool,
    /// Tenengrad sharpness score recorded when calibrated (used to detect thermal drift).
    pub last_focus_score: f64,
    /// UTC milliseconds of last calibration.
    pub updated_at_unix_ms: i64,
    /// Provenance tag (e.g. `"auto_ae_af_v2"` or `"operator:<id>"`).
    pub calibrated_by: String,
}

/// Convert [`CameraId`] to its stable database key.
#[must_use]
pub const fn camera_db_key(id: CameraId) -> &'static str {
    match id {
        CameraId::TopMark => "top_mark",
        CameraId::BottomComponent => "bottom_component",
    }
}

/// Storage error wrapper.
#[derive(Debug)]
pub enum StoreError {
    /// Underlying SQLite error.
    Sqlite(rusqlite::Error),
    /// Internal lock poisoned.
    LockPoisoned,
    /// A stored record is corrupt or inconsistent (named, never guessed).
    Invalid(String),
}

impl From<rusqlite::Error> for StoreError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sqlite(e)
    }
}

/// Thread-safe SQLite settings repository with WAL mode, schema migration, RAM cache and audit log.
pub struct SettingsRepository {
    conn: Mutex<Connection>,
    cache: RwLock<HashMap<(String, String), CameraSettings>>,
}

impl SettingsRepository {
    /// Open or create the SQLite database, run migrations, and warm the in-memory cache.
    ///
    /// # Errors
    /// [`StoreError`] if SQLite cannot open or migrate the file.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        let mut conn = Connection::open(path)?;
        conn.busy_timeout(Duration::from_secs(5))?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        Self::migrate(&mut conn)?;

        let repo = Self { conn: Mutex::new(conn), cache: RwLock::new(HashMap::new()) };
        repo.warm_cache()?;
        Ok(repo)
    }

    fn migrate(conn: &mut Connection) -> Result<(), StoreError> {
        let ver: i32 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
        if ver > SCHEMA_VERSION {
            return Err(StoreError::Invalid(format!(
                "settings schema version {ver} is newer than this build understands (max {SCHEMA_VERSION}) — the file was written by a newer build; do not downgrade it"
            )));
        }
        // Stepwise, in one transaction: a v1 database gains only the feeder
        // tables, and a fresh database gains both. `CREATE TABLE IF NOT
        // EXISTS` keeps each step idempotent. Each step stamps its own
        // version (not SCHEMA_VERSION) so a later step is never skipped by an
        // early stamp: the v3 step runs after this transaction commits.
        let tx = conn.transaction()?;
        if ver < 1 {
            tx.execute_batch(
                "CREATE TABLE IF NOT EXISTS camera_settings (
                    camera_id TEXT NOT NULL,
                    context_id TEXT NOT NULL,
                    exposure_us REAL NOT NULL CHECK (exposure_us > 0),
                    gain_db REAL NOT NULL CHECK (gain_db >= 0),
                    focus_z_steps INTEGER NOT NULL,
                    led_on INTEGER NOT NULL,
                    last_focus_score REAL NOT NULL,
                    updated_at_unix_ms INTEGER NOT NULL,
                    calibrated_by TEXT NOT NULL,
                    PRIMARY KEY (camera_id, context_id)
                );
                CREATE TABLE IF NOT EXISTS camera_settings_audit (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    camera_id TEXT NOT NULL,
                    context_id TEXT NOT NULL,
                    exposure_us REAL NOT NULL,
                    gain_db REAL NOT NULL,
                    focus_z_steps INTEGER NOT NULL,
                    last_focus_score REAL NOT NULL,
                    calibrated_by TEXT NOT NULL,
                    recorded_at_unix_ms INTEGER NOT NULL
                );",
            )?;
            tx.pragma_update(None, "user_version", 1)?;
        }
        if ver < 2 {
            tx.execute_batch(
                "CREATE TABLE IF NOT EXISTS feeder_calibration (
                    slot INTEGER PRIMARY KEY CHECK (slot BETWEEN 1 AND 80),
                    feeder_serial TEXT,
                    loaded_part TEXT,
                    pick_x_mm REAL,
                    pick_y_mm REAL,
                    baseline_z_steps INTEGER,
                    deepest_safe_z_steps INTEGER,
                    vacuum_verified INTEGER NOT NULL DEFAULT 0,
                    state TEXT NOT NULL CHECK (state IN ('not_measured', 'measured', 'invalidated')),
                    invalidation_reason TEXT,
                    updated_at_unix_ms INTEGER NOT NULL,
                    calibrated_by TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS feeder_head_z_trim (
                    slot INTEGER NOT NULL CHECK (slot BETWEEN 1 AND 80),
                    head_id INTEGER NOT NULL CHECK (head_id BETWEEN 1 AND 12),
                    trim_steps INTEGER NOT NULL,
                    PRIMARY KEY (slot, head_id)
                );
                CREATE TABLE IF NOT EXISTS feeder_calibration_audit (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    slot INTEGER NOT NULL,
                    event TEXT NOT NULL,
                    detail TEXT NOT NULL,
                    recorded_at_unix_ms INTEGER NOT NULL
                );",
            )?;
            tx.pragma_update(None, "user_version", 2)?;
        }
        tx.commit()?;
        // v3: Admin Teach tables (top_cam_nozzle_offsets, placement_settings,
        // board_fiducial_runs + audits). Runs in its own transaction inside
        // `migrate_to_v3`; idempotent, no-op once `user_version` is 3.
        crate::admin_store::migrate_to_v3(conn)?;
        Ok(())
    }

    fn warm_cache(&self) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT camera_id, context_id, exposure_us, gain_db, focus_z_steps,
                    led_on, last_focus_score, updated_at_unix_ms, calibrated_by
             FROM camera_settings",
        )?;
        let rows = stmt.query_map([], Self::map_row)?;
        let mut cache = self.cache.write().map_err(|_| StoreError::LockPoisoned)?;
        for row in rows {
            let s = row?;
            cache.insert((s.camera_id.clone(), s.context_id.clone()), s);
        }
        Ok(())
    }

    fn map_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<CameraSettings> {
        Ok(CameraSettings {
            camera_id: row.get(0)?,
            context_id: row.get(1)?,
            exposure_us: row.get(2)?,
            gain_db: row.get(3)?,
            focus_z_steps: row.get(4)?,
            led_on: row.get::<_, i32>(5)? != 0,
            last_focus_score: row.get(6)?,
            updated_at_unix_ms: row.get(7)?,
            calibrated_by: row.get(8)?,
        })
    }

    /// Load settings from RAM cache first (sub-microsecond), falling back to SQLite.
    ///
    /// # Errors
    /// [`StoreError`] on lock poisoning or SQLite error.
    pub fn load(
        &self,
        camera: CameraId,
        context_id: &str,
    ) -> Result<Option<CameraSettings>, StoreError> {
        let cam_key = camera_db_key(camera);
        {
            let cache = self.cache.read().map_err(|_| StoreError::LockPoisoned)?;
            if let Some(hit) = cache.get(&(cam_key.to_owned(), context_id.to_owned())) {
                return Ok(Some(hit.clone()));
            }
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let loaded = conn
            .query_row(
                "SELECT camera_id, context_id, exposure_us, gain_db, focus_z_steps,
                        led_on, last_focus_score, updated_at_unix_ms, calibrated_by
                 FROM camera_settings WHERE camera_id = ?1 AND context_id = ?2",
                params![cam_key, context_id],
                Self::map_row,
            )
            .optional()?;
        if let Some(ref s) = loaded {
            let mut cache = self.cache.write().map_err(|_| StoreError::LockPoisoned)?;
            cache.insert((s.camera_id.clone(), s.context_id.clone()), s.clone());
        }
        Ok(loaded)
    }

    /// Atomically persist settings + append an audit record + update RAM cache.
    ///
    /// # Errors
    /// [`StoreError`] on lock poisoning or SQLite error.
    pub fn save(&self, s: &CameraSettings) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        tx.execute(
            "INSERT INTO camera_settings (
                camera_id, context_id, exposure_us, gain_db, focus_z_steps,
                led_on, last_focus_score, updated_at_unix_ms, calibrated_by
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(camera_id, context_id) DO UPDATE SET
                exposure_us = excluded.exposure_us,
                gain_db = excluded.gain_db,
                focus_z_steps = excluded.focus_z_steps,
                led_on = excluded.led_on,
                last_focus_score = excluded.last_focus_score,
                updated_at_unix_ms = excluded.updated_at_unix_ms,
                calibrated_by = excluded.calibrated_by",
            params![
                s.camera_id,
                s.context_id,
                s.exposure_us,
                s.gain_db,
                s.focus_z_steps,
                i32::from(s.led_on),
                s.last_focus_score,
                s.updated_at_unix_ms,
                s.calibrated_by,
            ],
        )?;
        tx.execute(
            "INSERT INTO camera_settings_audit (
                camera_id, context_id, exposure_us, gain_db, focus_z_steps,
                last_focus_score, calibrated_by, recorded_at_unix_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                s.camera_id,
                s.context_id,
                s.exposure_us,
                s.gain_db,
                s.focus_z_steps,
                s.last_focus_score,
                s.calibrated_by,
                s.updated_at_unix_ms,
            ],
        )?;
        tx.commit()?;

        let mut cache = self.cache.write().map_err(|_| StoreError::LockPoisoned)?;
        cache.insert((s.camera_id.clone(), s.context_id.clone()), s.clone());
        Ok(())
    }

    // ------------------------------------------------------------------
    // Feeder bank (schema v2): the authoritative live calibration state.
    // ------------------------------------------------------------------
    //
    // One row per slot in `feeder_calibration`, one row per non-zero head
    // trim in `feeder_head_z_trim`, one audit line per mutation in
    // `feeder_calibration_audit` (Axiom A7). The consecutive-failure streak
    // is runtime state and is NOT persisted: a restart resets it to 0. The
    // invalidation itself IS persisted, so a restart never un-quarantines a
    // slot — it only forgives failures that had not yet tripped the
    // quarantine.

    /// Atomically persist one feeder slot (row + trims) and append an audit line.
    ///
    /// # Errors
    /// [`StoreError`] on lock poisoning or SQLite error.
    pub fn save_feeder_slot(&self, slot: &FeederSlotState) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction()?;
        let (state, pick_x, pick_y, baseline, deepest, vacuum, reason, at, by) =
            Self::slot_columns(slot)?;
        tx.execute(
            "INSERT INTO feeder_calibration (
                slot, feeder_serial, loaded_part, pick_x_mm, pick_y_mm,
                baseline_z_steps, deepest_safe_z_steps, vacuum_verified, state,
                invalidation_reason, updated_at_unix_ms, calibrated_by
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
             ON CONFLICT(slot) DO UPDATE SET
                feeder_serial = excluded.feeder_serial,
                loaded_part = excluded.loaded_part,
                pick_x_mm = excluded.pick_x_mm,
                pick_y_mm = excluded.pick_y_mm,
                baseline_z_steps = excluded.baseline_z_steps,
                deepest_safe_z_steps = excluded.deepest_safe_z_steps,
                vacuum_verified = excluded.vacuum_verified,
                state = excluded.state,
                invalidation_reason = excluded.invalidation_reason,
                updated_at_unix_ms = excluded.updated_at_unix_ms,
                calibrated_by = excluded.calibrated_by",
            params![
                slot.slot,
                slot.feeder_serial,
                slot.loaded_part,
                pick_x,
                pick_y,
                baseline,
                deepest,
                i32::from(vacuum),
                state,
                reason,
                at,
                by,
            ],
        )?;
        tx.execute("DELETE FROM feeder_head_z_trim WHERE slot = ?1", params![slot.slot])?;
        if let FeederCalibration::Measured {
            pick_depth: PickDepth::TaughtSteps { per_head_trim_steps, .. },
            ..
        } = &slot.calibration
        {
            for (head, trim) in per_head_trim_steps {
                tx.execute(
                    "INSERT INTO feeder_head_z_trim (slot, head_id, trim_steps) VALUES (?1, ?2, ?3)",
                    params![slot.slot, head.0, trim],
                )?;
            }
        }
        tx.execute(
            "INSERT INTO feeder_calibration_audit (slot, event, detail, recorded_at_unix_ms)
             VALUES (?1, 'slot_saved', ?2, ?3)",
            params![slot.slot, format!("state={state}"), at],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Append one audit line for a feeder event (swap, re-teach, bounce,
    /// quarantine) without changing the slot row.
    ///
    /// # Errors
    /// [`StoreError`] on lock poisoning or SQLite error.
    pub fn record_feeder_audit(
        &self,
        slot: u8,
        event: &str,
        detail: &str,
        at_unix_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        conn.execute(
            "INSERT INTO feeder_calibration_audit (slot, event, detail, recorded_at_unix_ms)
             VALUES (?1, ?2, ?3, ?4)",
            params![slot, event, detail, at_unix_ms],
        )?;
        Ok(())
    }

    /// Load the whole feeder bank from SQLite.
    ///
    /// # Errors
    /// [`StoreError::Invalid`] when a stored row is corrupt (a measured row
    /// without a pick point, an unknown state, an unparsable reason) — the
    /// store refuses rather than guessing. A measured row without a baseline
    /// degrades to [`PickDepth::NotTaught`]: the gate refuses it either way.
    pub fn load_feeder_bank(&self) -> Result<FeederBank, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let mut stmt = conn.prepare(
            "SELECT slot, feeder_serial, loaded_part, pick_x_mm, pick_y_mm,
                    baseline_z_steps, deepest_safe_z_steps, vacuum_verified, state,
                    invalidation_reason, updated_at_unix_ms, calibrated_by
             FROM feeder_calibration ORDER BY slot",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, Option<String>>(2)?,
                row.get::<_, Option<f64>>(3)?,
                row.get::<_, Option<f64>>(4)?,
                row.get::<_, Option<i64>>(5)?,
                row.get::<_, Option<i64>>(6)?,
                row.get::<_, i32>(7)? != 0,
                row.get::<_, String>(8)?,
                row.get::<_, Option<String>>(9)?,
                row.get::<_, i64>(10)?,
                row.get::<_, String>(11)?,
            ))
        })?;
        let mut trims: BTreeMap<u8, BTreeMap<HeadId, i64>> = BTreeMap::new();
        {
            let mut tstmt = conn.prepare(
                "SELECT slot, head_id, trim_steps FROM feeder_head_z_trim ORDER BY slot, head_id",
            )?;
            let trows = tstmt.query_map([], |row| {
                Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?, row.get::<_, i64>(2)?))
            })?;
            for row in trows {
                let (slot, head, trim) = row?;
                let Ok(slot_no) = u8::try_from(slot) else { continue };
                let Ok(head_no) = u8::try_from(head) else { continue };
                trims.entry(slot_no).or_default().insert(HeadId(head_no), trim);
            }
        }
        let mut bank = FeederBank::default();
        for row in rows {
            let (slot_no, serial, part, x, y, baseline, deepest, vacuum, state, reason, at, by) =
                row?;
            let Ok(slot) = u8::try_from(slot_no) else {
                return Err(StoreError::Invalid(format!(
                    "feeder_calibration row for slot {slot_no} outside 1..=255"
                )));
            };
            let calibration = match state.as_str() {
                "not_measured" => FeederCalibration::NotMeasured,
                "measured" => {
                    let (Some(px), Some(py)) = (x, y) else {
                        return Err(StoreError::Invalid(format!(
                            "feeder slot {slot} is 'measured' without a pick point"
                        )));
                    };
                    let depth = match (baseline, deepest) {
                        (Some(b), Some(m)) => PickDepth::TaughtSteps {
                            baseline_steps: b,
                            deepest_safe_steps: m,
                            per_head_trim_steps: trims.remove(&slot).unwrap_or_default(),
                            vacuum_verified: vacuum,
                        },
                        // A measured row without a baseline cannot resolve a
                        // depth: degrade to untaught, which the gate refuses.
                        _ => PickDepth::NotTaught,
                    };
                    FeederCalibration::Measured {
                        pick_x_mm: px,
                        pick_y_mm: py,
                        pick_depth: depth,
                        at_unix_millis: at,
                        calibrated_by: by,
                    }
                }
                "invalidated" => {
                    let reason_text = reason.as_deref().unwrap_or("");
                    let reason_parsed: InvalidationReason = serde_json::from_str(reason_text)
                        .map_err(|e| {
                            StoreError::Invalid(format!(
                                "feeder slot {slot} has an unparsable invalidation reason: {e}"
                            ))
                        })?;
                    FeederCalibration::Invalidated {
                        reason: reason_parsed,
                        last_x_mm: x.unwrap_or(0.0),
                        last_y_mm: y.unwrap_or(0.0),
                        at_unix_millis: at,
                    }
                }
                other => {
                    return Err(StoreError::Invalid(format!(
                        "feeder slot {slot} has unknown state {other:?}"
                    )));
                }
            };
            bank.upsert(FeederSlotState {
                slot,
                feeder_serial: serial,
                loaded_part: part,
                legacy_seed_xy_mm: None,
                calibration,
                consecutive_failures: 0,
                max_consecutive_failures:
                    smt_contract::feeder_bank::DEFAULT_MAX_CONSECUTIVE_FAILURES,
            });
        }
        Ok(bank)
    }

    /// The `feeder_calibration` columns for one slot state.
    #[allow(clippy::type_complexity)]
    fn slot_columns(
        slot: &FeederSlotState,
    ) -> Result<
        (
            &'static str,
            Option<f64>,
            Option<f64>,
            Option<i64>,
            Option<i64>,
            bool,
            Option<String>,
            i64,
            String,
        ),
        StoreError,
    > {
        match &slot.calibration {
            FeederCalibration::NotMeasured => {
                Ok(("not_measured", None, None, None, None, false, None, 0, String::new()))
            }
            FeederCalibration::Measured {
                pick_x_mm,
                pick_y_mm,
                pick_depth,
                at_unix_millis,
                calibrated_by,
            } => {
                let (baseline, deepest, vacuum) = match pick_depth {
                    PickDepth::NotTaught => (None, None, false),
                    PickDepth::TaughtSteps {
                        baseline_steps,
                        deepest_safe_steps,
                        vacuum_verified,
                        ..
                    } => (Some(*baseline_steps), Some(*deepest_safe_steps), *vacuum_verified),
                };
                Ok((
                    "measured",
                    Some(*pick_x_mm),
                    Some(*pick_y_mm),
                    baseline,
                    deepest,
                    vacuum,
                    None,
                    *at_unix_millis,
                    calibrated_by.clone(),
                ))
            }
            FeederCalibration::Invalidated { reason, last_x_mm, last_y_mm, at_unix_millis } => {
                let reason_json = serde_json::to_string(reason)
                    .map_err(|e| StoreError::Invalid(format!("cannot encode reason: {e}")))?;
                Ok((
                    "invalidated",
                    Some(*last_x_mm),
                    Some(*last_y_mm),
                    None,
                    None,
                    false,
                    Some(reason_json),
                    *at_unix_millis,
                    String::new(),
                ))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn now_ms() -> i64 {
        i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis())
            .unwrap_or(0)
    }

    fn sample(camera: CameraId, context: &str) -> CameraSettings {
        CameraSettings {
            camera_id: camera_db_key(camera).to_owned(),
            context_id: context.to_owned(),
            exposure_us: 4000.0,
            gain_db: 0.0,
            focus_z_steps: 600,
            led_on: true,
            last_focus_score: 1234.5,
            updated_at_unix_ms: now_ms(),
            calibrated_by: "test".to_owned(),
        }
    }

    #[test]
    fn save_load_round_trips_persists_and_audits() {
        let stem = format!("smt-vision-settings-test-{}", std::process::id());
        let path = std::env::temp_dir().join(format!("{stem}.db"));
        let _ = std::fs::remove_file(&path);
        let repo = SettingsRepository::open(&path).unwrap();
        let s = sample(CameraId::TopMark, "nozzle:1");
        repo.save(&s).unwrap();
        assert_eq!(repo.load(CameraId::TopMark, "nozzle:1").unwrap().unwrap(), s);
        assert_eq!(repo.load(CameraId::BottomComponent, "nozzle:1").unwrap(), None);

        // Overwrite the same key, drop, reopen: the new value persists and both
        // writes are in the audit table.
        let mut s2 = s.clone();
        s2.focus_z_steps = 618;
        repo.save(&s2).unwrap();
        drop(repo);
        let repo = SettingsRepository::open(&path).unwrap();
        assert_eq!(repo.load(CameraId::TopMark, "nozzle:1").unwrap().unwrap().focus_z_steps, 618);
        let audit: i64 = repo
            .conn
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM camera_settings_audit", [], |r| r.get(0))
            .unwrap();
        assert_eq!(audit, 2);
        drop(repo);
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(path.with_extension("db-wal"));
        let _ = std::fs::remove_file(path.with_extension("db-shm"));
    }

    fn temp_db(name: &str) -> std::path::PathBuf {
        let stem = format!("smt-vision-settings-test-{}-{name}", std::process::id());
        let path = std::env::temp_dir().join(format!("{stem}.db"));
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(path.with_extension("db-wal"));
        let _ = std::fs::remove_file(path.with_extension("db-shm"));
        path
    }

    fn remove_db(path: &std::path::Path) {
        let _ = std::fs::remove_file(path);
        let _ = std::fs::remove_file(path.with_extension("db-wal"));
        let _ = std::fs::remove_file(path.with_extension("db-shm"));
    }

    fn measured_slot(slot: u8) -> FeederSlotState {
        let mut st = FeederSlotState::seeded(slot, Some((-100.0, -400.0)), Some("R4K7".into()));
        st.feeder_serial = Some("FEED-1".into());
        let mut trims = BTreeMap::new();
        trims.insert(HeadId(4), -10);
        trims.insert(HeadId(6), 5);
        st.calibration = FeederCalibration::Measured {
            pick_x_mm: -99.7,
            pick_y_mm: -400.2,
            pick_depth: PickDepth::TaughtSteps {
                baseline_steps: -50,
                deepest_safe_steps: -60,
                per_head_trim_steps: trims,
                vacuum_verified: true,
            },
            at_unix_millis: 1_700_000_000_000,
            calibrated_by: "teach-depth".into(),
        };
        st
    }

    #[test]
    fn v1_to_v3_migration_preserves_camera_settings() {
        let path = temp_db("v1tov2");
        // Build a genuine v1 database by hand: v1 tables + user_version 1.
        {
            let conn = Connection::open(&path).unwrap();
            conn.busy_timeout(Duration::from_secs(5)).unwrap();
            conn.pragma_update(None, "journal_mode", "WAL").unwrap();
            conn.execute_batch(
                "CREATE TABLE camera_settings (
                    camera_id TEXT NOT NULL, context_id TEXT NOT NULL,
                    exposure_us REAL NOT NULL, gain_db REAL NOT NULL,
                    focus_z_steps INTEGER NOT NULL, led_on INTEGER NOT NULL,
                    last_focus_score REAL NOT NULL, updated_at_unix_ms INTEGER NOT NULL,
                    calibrated_by TEXT NOT NULL,
                    PRIMARY KEY (camera_id, context_id));
                CREATE TABLE camera_settings_audit (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    camera_id TEXT NOT NULL, context_id TEXT NOT NULL,
                    exposure_us REAL NOT NULL, gain_db REAL NOT NULL,
                    focus_z_steps INTEGER NOT NULL, last_focus_score REAL NOT NULL,
                    calibrated_by TEXT NOT NULL, recorded_at_unix_ms INTEGER NOT NULL);",
            )
            .unwrap();
            conn.execute(
                "INSERT INTO camera_settings VALUES ('top_mark', 'nozzle:1', 4000.0, 0.0, 600, 1, 1234.5, 1700000000000, 'test')",
                [],
            )
            .unwrap();
            conn.pragma_update(None, "user_version", 1).unwrap();
            drop(conn);
        }
        let repo = SettingsRepository::open(&path).unwrap();
        // The camera row survived the migration, and the schema is v3
        // (v1 -> v2 feeder bank -> v3 Admin Teach, in one open).
        assert_eq!(repo.load(CameraId::TopMark, "nozzle:1").unwrap().unwrap().focus_z_steps, 600);
        let ver: i32 = repo
            .conn
            .lock()
            .unwrap()
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .unwrap();
        assert_eq!(ver, 3);
        let feeder_tables: i64 = repo
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name LIKE 'feeder%'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(feeder_tables, 3, "feeder_calibration + trims + audit");
        let admin_tables: i64 = repo
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN \
                 ('top_cam_nozzle_offsets', 'placement_settings', 'board_fiducial_runs')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(admin_tables, 3, "v3 admin tables");
        assert_eq!(repo.load_feeder_bank().unwrap().slots().count(), 0);
        drop(repo);
        remove_db(&path);
    }

    #[test]
    fn newer_schema_version_is_refused_not_downgraded() {
        let path = temp_db("newer-schema");
        {
            let conn = Connection::open(&path).unwrap();
            conn.pragma_update(None, "user_version", 99).unwrap();
            drop(conn);
        }
        let err = match SettingsRepository::open(&path) {
            Ok(_) => panic!("version 99 must refuse"),
            Err(e) => e,
        };
        assert!(matches!(err, StoreError::Invalid(_)), "{err:?}");
        if let StoreError::Invalid(msg) = err {
            assert!(msg.contains("newer"), "{msg}");
        }
        remove_db(&path);
    }

    #[test]
    fn feeder_slots_round_trip_with_trims_and_invalidation() {
        let path = temp_db("feeder-rt");
        let repo = SettingsRepository::open(&path).unwrap();
        repo.save_feeder_slot(&measured_slot(16)).unwrap();

        let mut invalidated =
            FeederSlotState::seeded(18, Some((-200.0, -400.0)), Some("C1uF".into()));
        invalidated.calibration = FeederCalibration::Invalidated {
            reason: InvalidationReason::ConsecutivePickFailures { failures: 3 },
            last_x_mm: -199.8,
            last_y_mm: -400.1,
            at_unix_millis: 1_700_000_000_001,
        };
        repo.save_feeder_slot(&invalidated).unwrap();
        repo.record_feeder_audit(18, "quarantined", "3 consecutive failures", 1_700_000_000_001)
            .unwrap();

        let bank = repo.load_feeder_bank().unwrap();
        let s16 = bank.get(16).expect("slot 16");
        assert_eq!(s16.feeder_serial.as_deref(), Some("FEED-1"));
        assert_eq!(s16.loaded_part.as_deref(), Some("R4K7"));
        match &s16.calibration {
            FeederCalibration::Measured { pick_x_mm, pick_y_mm, pick_depth, .. } => {
                assert_eq!((*pick_x_mm, *pick_y_mm), (-99.7, -400.2));
                match pick_depth {
                    PickDepth::TaughtSteps {
                        baseline_steps,
                        deepest_safe_steps,
                        per_head_trim_steps,
                        vacuum_verified,
                    } => {
                        assert_eq!((*baseline_steps, *deepest_safe_steps), (-50, -60));
                        assert_eq!(per_head_trim_steps.get(&HeadId(4)), Some(&-10));
                        assert_eq!(per_head_trim_steps.get(&HeadId(6)), Some(&5));
                        assert!(vacuum_verified);
                    }
                    PickDepth::NotTaught => panic!("depth should be taught"),
                }
            }
            other => panic!("slot 16 should be measured, got {other:?}"),
        }
        // The gate passes on the reloaded bank: the stored depth resolves.
        assert!(bank.admits(16, "R4K7", HeadId(4)).is_ok());
        assert_eq!(
            bank.admits(16, "R4K7", HeadId(6)).unwrap().z_steps,
            -45,
            "trim +5 applies on reload"
        );
        let s18 = bank.get(18).expect("slot 18");
        assert!(matches!(
            s18.calibration,
            FeederCalibration::Invalidated {
                reason: InvalidationReason::ConsecutivePickFailures { failures: 3 },
                ..
            }
        ));
        assert!(bank.admits(18, "C1uF", HeadId(4)).is_err());
        let audit: i64 = repo
            .conn
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM feeder_calibration_audit", [], |r| r.get(0))
            .unwrap();
        assert_eq!(audit, 3, "two saves + one explicit audit line");
        drop(repo);
        remove_db(&path);
    }

    #[test]
    fn a_measured_row_without_a_pick_point_is_refused_not_guessed() {
        let path = temp_db("feeder-corrupt");
        let repo = SettingsRepository::open(&path).unwrap();
        repo.conn
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO feeder_calibration
                 (slot, state, updated_at_unix_ms, calibrated_by)
                 VALUES (16, 'measured', 1, 'test')",
                [],
            )
            .unwrap();
        assert!(matches!(repo.load_feeder_bank(), Err(StoreError::Invalid(_))));
        drop(repo);
        remove_db(&path);
    }
}
