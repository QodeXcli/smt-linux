//! Persistent SQLite camera/focus/LED profile store with in-memory read cache and audit log.

#![cfg(feature = "sqlite-store")]

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Mutex, RwLock};
use std::time::Duration;

use crate::camera::CameraId;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};

const SCHEMA_VERSION: i32 = 1;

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
        if ver < SCHEMA_VERSION {
            let tx = conn.transaction()?;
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
            tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
            tx.commit()?;
        }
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
}
