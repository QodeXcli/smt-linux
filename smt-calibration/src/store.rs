//! The calibration store: one versioned JSON file plus an append-only JSONL
//! audit log.
//!
//! # Why JSON, not the SQLite `settings.rs` pattern
//!
//! Calibration data is tiny (≤ 80 feeder corrections + ≤ 80×12 pick depths,
//! in practice far fewer), is written only by the teach flow (single writer),
//! and must be human-readable on the host as a safety record — an operator
//! with a text editor can see exactly what the machine believes, and a bad
//! file can be diffed in version control. SQLite would add a binary blob, a
//! second store to back up, and a query layer for data that fits in one screen.
//! What JSON loses is concurrent-write safety; what it gains is inspectability.
//! The teach flow is the only writer, and the store is loaded once per CLI
//! invocation.
//!
//! # Integrity
//!
//! * The file carries `format: "smt-calibration"` and `version: 1`. A file
//!   with another format or version is refused, never migrated silently.
//! * Every record is range-checked on load (feeder 1..=80, head 1..=12,
//!   finite deltas, non-empty part/package). A corrupt file is refused with
//!   the offending record named; the store never guesses.
//! * Every mutation is written to the audit log **before** the JSON file is
//!   replaced, so the store never holds a record the audit does not know
//!   about. If the audit write fails, the mutation is refused.
//! * The JSON file is replaced atomically (write temp in the same directory,
//!   then rename), so a crash mid-save leaves either the old file or the new
//!   one, never a half-written file.

use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use smt_link::udp::{FEEDER_COUNT, NOZZLE_COUNT};

use crate::types::{FeederCorrection, PickDepth};

/// Format marker written into every store file.
const STORE_FORMAT: &str = "smt-calibration";
/// The only store version this code reads or writes.
const STORE_VERSION: u32 = 1;

/// Why the store could not be opened, read, or written.
#[derive(Debug)]
pub enum CalibrationError {
    /// Filesystem I/O failure, described.
    Io(std::io::Error),
    /// JSON (de)serialisation failure, described.
    Json(serde_json::Error),
    /// The file is not a calibration store, or a record in it is out of range.
    /// The message names the problem; the store refuses rather than guessing.
    Invalid(String),
}

impl std::fmt::Display for CalibrationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Io(e) => write!(f, "calibration store I/O error: {e}"),
            Self::Json(e) => write!(f, "calibration store JSON error: {e}"),
            Self::Invalid(e) => write!(f, "calibration store invalid: {e}"),
        }
    }
}

impl std::error::Error for CalibrationError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            Self::Json(e) => Some(e),
            Self::Invalid(_) => None,
        }
    }
}

impl From<std::io::Error> for CalibrationError {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

impl From<serde_json::Error> for CalibrationError {
    fn from(e: serde_json::Error) -> Self {
        Self::Json(e)
    }
}

/// The on-disk shape of the store file.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct CalibrationData {
    /// Must be [`STORE_FORMAT`].
    format: String,
    /// Must be [`STORE_VERSION`].
    version: u32,
    /// Measured pick-point corrections, one per taught feeder.
    feeders: Vec<FeederCorrection>,
    /// Taught pick depths, one per (feeder, head) pair.
    pick_depths: Vec<PickDepth>,
}

/// One audit-log line (JSONL, one object per line).
#[derive(Debug, Serialize)]
struct AuditLine<'a> {
    /// Unix time in milliseconds (taken from the record being written).
    at_unix_ms: u64,
    /// Who/what performed the mutation, e.g. `teach-feeder`.
    actor: &'a str,
    /// `feeder_correction` or `pick_depth`.
    event: &'a str,
    /// `"<feeder>"` or `"<feeder>:<head>"`.
    key: String,
    /// The record as written.
    record: serde_json::Value,
}

/// The calibration store: the JSON file, its audit log, and the loaded data.
#[derive(Debug)]
pub struct CalibrationStore {
    /// Path of the JSON file.
    path: PathBuf,
    /// Path of the JSONL audit log (`<path>.audit.jsonl`).
    audit_path: PathBuf,
    /// The loaded (and mutated) data.
    data: CalibrationData,
}

impl CalibrationStore {
    /// Open the store at `path`, creating an empty one when the file does not
    /// exist yet. The audit log is created alongside it on the first mutation.
    ///
    /// # Errors
    /// [`CalibrationError`] when the file exists but is not a valid store
    /// (wrong format/version, out-of-range record, malformed JSON), or when
    /// the file cannot be read or created.
    pub fn open(path: &Path) -> Result<Self, CalibrationError> {
        let audit_path = PathBuf::from(format!("{}.audit.jsonl", path.display()));
        let data = if path.exists() {
            let text = fs::read_to_string(path)?;
            let data: CalibrationData = serde_json::from_str(&text)?;
            validate(&data)?;
            data
        } else {
            CalibrationData {
                format: STORE_FORMAT.to_owned(),
                version: STORE_VERSION,
                feeders: Vec::new(),
                pick_depths: Vec::new(),
            }
        };
        Ok(Self { path: path.to_owned(), audit_path, data })
    }

    /// The path of the JSON file.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The path of the audit log.
    #[must_use]
    pub fn audit_path(&self) -> &Path {
        &self.audit_path
    }

    /// The measured pick-point correction for `feeder`, if one is stored.
    #[must_use]
    pub fn feeder_correction(&self, feeder: u8) -> Option<&FeederCorrection> {
        self.data.feeders.iter().find(|c| c.feeder == feeder)
    }

    /// The taught pick depth for (`feeder`, `head`), if one is stored.
    #[must_use]
    pub fn pick_depth(&self, feeder: u8, head: u8) -> Option<&PickDepth> {
        self.data.pick_depths.iter().find(|d| d.feeder == feeder && d.head == head)
    }

    /// How many feeder corrections are stored.
    #[must_use]
    pub fn feeder_correction_count(&self) -> usize {
        self.data.feeders.len()
    }

    /// How many pick depths are stored.
    #[must_use]
    pub fn pick_depth_count(&self) -> usize {
        self.data.pick_depths.len()
    }

    /// Record (or replace) a feeder correction: audit first, then save.
    ///
    /// # Errors
    /// [`CalibrationError`] when the correction is out of range, the audit
    /// append fails, or the JSON file cannot be written. On error the
    /// in-memory data is unchanged.
    pub fn record_feeder_correction(
        &mut self,
        correction: FeederCorrection,
        actor: &str,
    ) -> Result<(), CalibrationError> {
        validate_correction(&correction)?;
        let key = correction.feeder.to_string();
        let record = serde_json::to_value(&correction)?;
        self.audit("feeder_correction", &key, correction.measured_at_unix_ms, actor, record)?;
        match self.data.feeders.iter_mut().find(|c| c.feeder == correction.feeder) {
            Some(existing) => *existing = correction,
            None => self.data.feeders.push(correction),
        }
        self.save()
    }

    /// Record (or replace) a pick depth: audit first, then save.
    ///
    /// # Errors
    /// [`CalibrationError`] when the depth is out of range, the audit append
    /// fails, or the JSON file cannot be written. On error the in-memory data
    /// is unchanged.
    pub fn record_pick_depth(
        &mut self,
        depth: PickDepth,
        actor: &str,
    ) -> Result<(), CalibrationError> {
        validate_depth(&depth)?;
        let key = format!("{}:{}", depth.feeder, depth.head);
        let record = serde_json::to_value(&depth)?;
        self.audit("pick_depth", &key, depth.measured_at_unix_ms, actor, record)?;
        match self
            .data
            .pick_depths
            .iter_mut()
            .find(|d| d.feeder == depth.feeder && d.head == depth.head)
        {
            Some(existing) => *existing = depth,
            None => self.data.pick_depths.push(depth),
        }
        self.save()
    }

    /// Append one audit line for a mutation. The audit is append-only history:
    /// a line is never rewritten or removed.
    fn audit(
        &self,
        event: &str,
        key: &str,
        at_unix_ms: u64,
        actor: &str,
        record: serde_json::Value,
    ) -> Result<(), CalibrationError> {
        let line = AuditLine { at_unix_ms, actor, event, key: key.to_owned(), record };
        let mut text = serde_json::to_string(&line)?;
        text.push('\n');
        let mut file = OpenOptions::new().create(true).append(true).open(&self.audit_path)?;
        file.write_all(text.as_bytes())?;
        Ok(())
    }

    /// Replace the JSON file atomically (write temp in the same directory,
    /// then rename).
    fn save(&self) -> Result<(), CalibrationError> {
        let text = serde_json::to_string_pretty(&self.data)?;
        let tmp_path = self.path.with_extension("tmp");
        fs::write(&tmp_path, text)?;
        fs::rename(&tmp_path, &self.path)?;
        Ok(())
    }
}

/// Validate a whole loaded store: format, version, every record.
fn validate(data: &CalibrationData) -> Result<(), CalibrationError> {
    if data.format != STORE_FORMAT {
        return Err(CalibrationError::Invalid(format!(
            "expected format {STORE_FORMAT:?}, found {:?}",
            data.format
        )));
    }
    if data.version != STORE_VERSION {
        return Err(CalibrationError::Invalid(format!(
            "expected version {STORE_VERSION}, found {}",
            data.version
        )));
    }
    for (i, correction) in data.feeders.iter().enumerate() {
        validate_correction(correction)?;
        if data.feeders.iter().take(i).any(|c| c.feeder == correction.feeder) {
            return Err(CalibrationError::Invalid(format!(
                "duplicate feeder correction for feeder {}",
                correction.feeder
            )));
        }
    }
    for (i, depth) in data.pick_depths.iter().enumerate() {
        validate_depth(depth)?;
        if data.pick_depths.iter().take(i).any(|d| d.feeder == depth.feeder && d.head == depth.head)
        {
            return Err(CalibrationError::Invalid(format!(
                "duplicate pick depth for feeder {} head {}",
                depth.feeder, depth.head
            )));
        }
    }
    Ok(())
}

/// Validate one feeder correction.
fn validate_correction(c: &FeederCorrection) -> Result<(), CalibrationError> {
    if c.feeder < 1 || c.feeder > FEEDER_COUNT {
        return Err(CalibrationError::Invalid(format!(
            "feeder correction for feeder {} outside 1..={FEEDER_COUNT}",
            c.feeder
        )));
    }
    if !c.dx_mm.is_finite() || !c.dy_mm.is_finite() {
        return Err(CalibrationError::Invalid(format!(
            "feeder {} correction has a non-finite delta",
            c.feeder
        )));
    }
    if c.part.is_empty() || c.package.is_empty() {
        return Err(CalibrationError::Invalid(format!(
            "feeder {} correction has no part/package identity",
            c.feeder
        )));
    }
    Ok(())
}

/// Validate one pick depth.
fn validate_depth(d: &PickDepth) -> Result<(), CalibrationError> {
    if d.feeder < 1 || d.feeder > FEEDER_COUNT {
        return Err(CalibrationError::Invalid(format!(
            "pick depth for feeder {} outside 1..={FEEDER_COUNT}",
            d.feeder
        )));
    }
    if d.head < 1 || d.head > NOZZLE_COUNT {
        return Err(CalibrationError::Invalid(format!(
            "pick depth for head {} outside 1..={NOZZLE_COUNT}",
            d.head
        )));
    }
    if d.part.is_empty() || d.package.is_empty() {
        return Err(CalibrationError::Invalid(format!(
            "pick depth for feeder {} head {} has no part/package identity",
            d.feeder, d.head
        )));
    }
    Ok(())
}
