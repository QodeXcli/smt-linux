//! The live calibration store: [`BankStore`] — a
//! [`FeederBank`](smt_contract::feeder_bank::FeederBank) persisted in SQLite
//! through [`SettingsRepository`](smt_vision::settings::SettingsRepository)
//! (SCHEMA_VERSION 2).
//!
//! # One source of truth
//!
//! The SQLite file (default `./calibration.db`, `--store`) is the only
//! calibration store. The JSON `calibration.json` + `.audit.jsonl` store of
//! the previous step is **retired and removed**: no taught data ever lived in
//! it — every store started empty and every machine run refused until taught
//! — so there is nothing to migrate. Nothing in this crate reads the JSON
//! files; if one is left beside the database it is inert. The CLI's `--store`
//! now takes the SQLite path.
//!
//! # Seeding
//!
//! [`BankStore::load_bank_for_job`] returns the stored bank with missing
//! slots seeded from the job file's feeder table — in memory only, never
//! persisted until a teach records. The table XY is the seed pick point and
//! the job's part/package is the loaded identity. A stored slot whose loaded
//! part differs from the job's is invalidated on load (a reel was reloaded or
//! the feeder was swapped since the last run) — the bank, not the job file,
//! decides what is calibrated.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use smt_contract::feeder_bank::{FeederBank, FeederSlotState};
use smt_contract::pneumatic::HeadId;
use smt_job::job::JobPlan;
use smt_vision::camera::CameraId;
use smt_vision::settings::{CameraSettings, SettingsRepository, StoreError};

/// The calibration store: a [`FeederBank`] backed by one SQLite file.
pub struct BankStore {
    repo: SettingsRepository,
    /// The SQLite path, for diagnostics.
    pub path: PathBuf,
}

/// Format a [`StoreError`] as an operator-facing message.
fn store_err(e: StoreError) -> String {
    match e {
        StoreError::Sqlite(e) => e.to_string(),
        StoreError::LockPoisoned => "settings store lock poisoned".to_owned(),
        StoreError::Invalid(msg) => msg,
    }
}

impl BankStore {
    /// Open (or create) the store at `path`, running the v1 → v2 migration
    /// when the file holds v1 camera settings.
    ///
    /// # Errors
    /// When the file cannot be opened, the schema cannot be created, or the
    /// stored schema version is newer than this build understands.
    pub fn open(path: &Path) -> Result<Self, String> {
        let repo = SettingsRepository::open(path).map_err(store_err)?;
        Ok(Self { repo, path: path.to_owned() })
    }

    /// Load the stored bank (empty when the store is fresh).
    ///
    /// # Errors
    /// When the stored rows cannot be read.
    pub fn load_bank(&self) -> Result<FeederBank, String> {
        self.repo.load_feeder_bank().map_err(store_err)
    }

    /// Persist one slot (row + trims + audit, one transaction).
    ///
    /// # Errors
    /// When the write fails.
    pub fn save_slot(&mut self, slot: &FeederSlotState) -> Result<(), String> {
        self.repo.save_feeder_slot(slot).map_err(store_err)
    }

    /// Persist every slot of the bank (one transaction per slot). The
    /// executor calls this after draining a bounce event or recording pick
    /// results, when several slots may have changed at once.
    ///
    /// # Errors
    /// When a write fails; earlier slots in the iteration may already be
    /// persisted. The caller re-runs the save on the next cycle.
    pub fn save_bank(&mut self, bank: &FeederBank) -> Result<(), String> {
        for slot in bank.slots() {
            self.save_slot(slot)?;
        }
        Ok(())
    }

    /// Append one audit row for a slot.
    ///
    /// # Errors
    /// When the write fails.
    pub fn record_audit(
        &mut self,
        slot: u8,
        event: &str,
        detail: &str,
        at_unix_ms: i64,
    ) -> Result<(), String> {
        self.repo.record_feeder_audit(slot, event, detail, at_unix_ms).map_err(store_err)
    }

    /// Per-head Z trims from the bottom camera's focus calibration, in
    /// steps: `focus_z_steps[head] − focus_z_steps[ref_head]` for every head
    /// with focus data, keyed by head. Focus lives in this same SQLite file
    /// under (`bottom_component`, `nozzle:<head>`).
    ///
    /// Empty when the reference head has no focus data (no focus calibration
    /// yet) — the caller records no trims rather than inventing them. Heads
    /// without focus data are skipped (trim 0). The trims are initial values
    /// only: a pick test confirms them, and the gate refuses a trimmed
    /// target past the depth ceiling.
    ///
    /// # Errors
    /// When the focus rows cannot be read.
    pub fn focus_trims(&self, ref_head: u8) -> Result<BTreeMap<HeadId, i64>, String> {
        let ref_focus = self
            .repo
            .load(CameraId::BottomComponent, &format!("nozzle:{ref_head}"))
            .map_err(store_err)?
            .map(|s| s.focus_z_steps);
        let Some(ref_focus) = ref_focus else { return Ok(BTreeMap::new()) };
        let mut trims = BTreeMap::new();
        for head in 1..=12_u8 {
            if head == ref_head {
                continue;
            }
            if let Some(s) = self
                .repo
                .load(CameraId::BottomComponent, &format!("nozzle:{head}"))
                .map_err(store_err)?
            {
                trims.insert(HeadId(head), s.focus_z_steps - ref_focus);
            }
        }
        Ok(trims)
    }

    /// Load the stored settings for one camera + scenario (`"nozzle:N"`).
    ///
    /// `None` means never taught — the caller must show "not taught", never a
    /// default focus position.
    ///
    /// # Errors
    /// When the settings rows cannot be read.
    pub fn load_camera_settings(
        &self,
        camera: CameraId,
        context_id: &str,
    ) -> Result<Option<CameraSettings>, String> {
        self.repo.load(camera, context_id).map_err(store_err)
    }

    /// Persist one camera's settings (focus position, exposure, gain) + audit.
    ///
    /// # Errors
    /// When the settings rows cannot be written.
    pub fn save_camera_settings(&mut self, s: &CameraSettings) -> Result<(), String> {
        self.repo.save(s).map_err(store_err)
    }

    /// Load the stored bank and seed the slots the job needs that the store
    /// does not know yet — in memory only. A stored slot whose loaded part
    /// differs from the job's part is invalidated on load (the reel was
    /// reloaded or the feeder swapped since the last run). Seeds are never
    /// persisted by this call: a teach records them.
    ///
    /// # Errors
    /// When the stored bank cannot be read.
    pub fn load_bank_for_job(&self, job: &JobPlan, now_unix_ms: i64) -> Result<FeederBank, String> {
        let mut bank = self.load_bank()?;
        for assignment in job.feeders.slots() {
            let Ok(slot) = u8::try_from(assignment.index) else { continue };
            if bank.get(slot).is_none() {
                bank.upsert(FeederSlotState::seeded(
                    slot,
                    Some((assignment.x_mm, assignment.y_mm)),
                    assignment.part.clone(),
                ));
            } else if let Some(part) = &assignment.part {
                // The serial is unknown to the job file; a part change alone
                // is a reel reload (same feeder, new reel).
                bank.notify_slot_loaded(slot, None, Some(part.clone()), now_unix_ms);
            }
        }
        Ok(bank)
    }
}

/// Drain one latched feeder-bounce event into the bank: every slot is
/// invalidated (the board names no slot), per Axiom A7. Returns `true` when
/// anything was invalidated — the caller persists the bank and reports it.
///
/// The executor calls this after draining the router's bounce latch (see
/// `MachineRouter::take_bounce_event`).
pub fn apply_bounce_event(bank: &mut FeederBank, at_unix_ms: i64) -> bool {
    bank.invalidate_all_on_bounce(at_unix_ms)
}

/// Record one pick result into the bank (Axiom A9 quarantine): a success
/// clears the consecutive-failure streak; a failure increments it and, at
/// three consecutive failures, invalidates the slot. Returns `true` when the
/// slot was invalidated by this result — the caller persists the bank and
/// reports it.
pub fn record_pick_result(bank: &mut FeederBank, slot: u8, success: bool, at_unix_ms: i64) -> bool {
    if success {
        bank.note_pick_success(slot);
        false
    } else {
        bank.note_pick_failure(slot, at_unix_ms)
    }
}
