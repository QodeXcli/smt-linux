//! # smt-migration
//!
//! Parsers that migrate the legacy machine's tuned parameter files into typed
//! `smt-contract` values, per `CLAUDE.md` item 4. Unlike `smt-contract`, this crate
//! performs I/O and depends on `std`; it sits above the contract layer in the
//! dependency graph (Axiom A8).
//!
//! ## What the real files revealed
//!
//! These parsers were written against the actual exported files, not the
//! reverse-engineering report, and the two disagree in ways that matter:
//!
//! | Report said | The files show |
//! |---|---|
//! | 12 feeder slots | **80 feeder positions** in two banks ([`feeder`]) |
//! | `pbsj.txt` is a 100-point *height-warping grid* | it is a **panel array** of 100 board X/Y positions, no Z at all ([`panel`]) |
//! | `fzku.txt` column 2 is "Head Speed" | it is the **nozzle number** for the package ([`package`]) |
//! | nozzle identity undocumented | it is **configured per head** in `xzsj.txt`, `无` = empty ([`nozzle`]) |
//! | camera distortion model unknown | centre/scales/distortion are in `xjsj.txt`; the Halcon `.tup` files are the authoritative model ([`optics`]) |
//!
//! ## Encoding
//!
//! The files are a mix of UTF-16 LE, UTF-8-with-BOM, and ASCII. [`encoding::decode`]
//! detects and normalises each, so a UTF-16 file is never read byte-wise (which would
//! turn every number into unparseable NUL-interleaved text).
//!
//! ## Secrets stay out of the repository
//!
//! `贴片机运行参数.txt` and `dsznkj.bf` carry a software licence fingerprint, and one
//! file carries a Windows path with an account name. [`machine::parse`] redacts both
//! before any value is stored (see that module). Callers of [`load_dir`] therefore
//! never receive the licence material, and it cannot be committed by accident.
//!
//! ## Migration is not validation
//!
//! Everything produced here is *migrated*, not *validated*: it worked on the legacy
//! firmware under different timing. The bridge in [`bridge`] tags each value
//! `ParameterSource::MigratedLegacyCalibration` and `ValidationState::Unvalidated`, and
//! `smt_contract::profile::freeze` refuses a production profile built on unvalidated
//! parameters. Re-verifying against the machine under the new software is a separate,
//! required step.

// Test code indexes fixtures freely; an out-of-bounds index there is a failing test,
// which is the point. Library indexing is annotated at each site.
#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod encoding;
pub mod record;
pub mod section;

pub mod feeder;
pub mod machine;
pub mod nozzle;
pub mod optics;
pub mod package;
pub mod panel;
/// HALCON `.tup` parser: the authoritative camera HomMat2D model (closes the distortion gap).
pub mod tup;
pub mod vacuum;

pub mod bridge;
pub mod freeze_bridge;

use std::path::{Path, PathBuf};

/// The machine's physical configuration, as confirmed by the owner.
///
/// The files carry more rows than this (64 feeder rows, 12 nozzle rows) because those
/// are capacity, not fitment. These are the real counts and are what the profile's
/// structural parameters should use.
pub mod machine_config {
    /// Number of placement heads actually fitted.
    pub const HEADS: u16 = 8;
    /// Number of feeder positions on the machine.
    pub const FEEDERS: u16 = 80;
}

/// Everything parsed from a legacy parameter directory.
///
/// Each field is `Result`-free because parse errors surface at [`load_dir`] time; a
/// field is `None` only when the corresponding file was absent.
#[derive(Debug, Clone, PartialEq)]
pub struct LegacyFiles {
    /// `fdsj.txt` — feeder coordinates.
    pub feeders: Option<feeder::FeederFile>,
    /// `xzsj.txt` — per-head nozzle table.
    pub nozzles: Option<nozzle::NozzleFile>,
    /// `pbsj.txt` — panel array.
    pub panel: Option<panel::PanelFile>,
    /// `fzku.txt` — package library.
    pub packages: Option<package::PackageFile>,
    /// `xjsj.txt` — camera calibration.
    pub camera: Option<optics::CameraCalibration>,
    /// `gdsj.txt` — vacuum threshold.
    pub vacuum: Option<vacuum::VacuumConfig>,
    /// `贴片机运行参数.txt` — operating params, secrets redacted.
    pub machine: Option<machine::MachineParams>,
}

/// Why loading a directory failed.
#[derive(Debug)]
pub enum LoadError {
    /// A file could not be read from disk.
    Io {
        /// The file that failed.
        path: PathBuf,
        /// The underlying error.
        source: std::io::Error,
    },
    /// A file could not be decoded to text.
    Decode {
        /// The file that failed.
        path: PathBuf,
        /// What went wrong.
        source: encoding::DecodeError,
    },
    /// A file decoded but did not parse.
    Parse {
        /// The file that failed.
        path: PathBuf,
        /// The human-readable reason.
        detail: String,
    },
}

impl std::fmt::Display for LoadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LoadError::Io { path, source } => write!(f, "reading {}: {source}", path.display()),
            LoadError::Decode { path, source } => {
                write!(f, "decoding {}: {source:?}", path.display())
            }
            LoadError::Parse { path, detail } => write!(f, "parsing {}: {detail}", path.display()),
        }
    }
}

impl std::error::Error for LoadError {}

/// Read and decode one file if it exists; `Ok(None)` if it is absent.
fn read_text(dir: &Path, name: &str) -> Result<Option<String>, LoadError> {
    let path = dir.join(name);
    if !path.exists() {
        return Ok(None);
    }
    let bytes =
        std::fs::read(&path).map_err(|source| LoadError::Io { path: path.clone(), source })?;
    let decoded = encoding::decode(&bytes)
        .map_err(|source| LoadError::Decode { path: path.clone(), source })?;
    Ok(Some(decoded.text))
}

/// Load every recognised parameter file from `dir`.
///
/// Missing files are tolerated (their field is `None`); a present-but-malformed file is
/// an error naming the file. The operating-params file is looked up under its Chinese
/// name and an ASCII fallback, since exports vary.
///
/// # Errors
/// [`LoadError`] on the first file that cannot be read, decoded, or parsed.
pub fn load_dir(dir: impl AsRef<Path>) -> Result<LegacyFiles, LoadError> {
    let dir = dir.as_ref();
    let parse_err = |path: PathBuf| {
        move |e: record::FieldError| LoadError::Parse { path, detail: e.to_string() }
    };

    let feeders = match read_text(dir, "fdsj.txt")? {
        Some(t) => Some(feeder::parse(&t).map_err(parse_err(dir.join("fdsj.txt")))?),
        None => None,
    };
    let nozzles = match read_text(dir, "xzsj.txt")? {
        Some(t) => Some(nozzle::parse(&t).map_err(parse_err(dir.join("xzsj.txt")))?),
        None => None,
    };
    let panel = match read_text(dir, "pbsj.txt")? {
        Some(t) => Some(panel::parse(&t).map_err(parse_err(dir.join("pbsj.txt")))?),
        None => None,
    };
    let packages = match read_text(dir, "fzku.txt")? {
        Some(t) => Some(package::parse(&t).map_err(parse_err(dir.join("fzku.txt")))?),
        None => None,
    };
    let camera = match read_text(dir, "xjsj.txt")? {
        Some(t) => Some(optics::parse_camera(&t).map_err(|e| LoadError::Parse {
            path: dir.join("xjsj.txt"),
            detail: format!("{e:?}"),
        })?),
        None => None,
    };
    let vacuum = match read_text(dir, "gdsj.txt")? {
        Some(t) => Some(vacuum::parse(&t).map_err(|e| LoadError::Parse {
            path: dir.join("gdsj.txt"),
            detail: format!("{e:?}"),
        })?),
        None => None,
    };
    let machine = machine_params(dir)?;

    Ok(LegacyFiles { feeders, nozzles, panel, packages, camera, vacuum, machine })
}

/// The operating-params file has a Chinese name; try it, then an ASCII fallback.
fn machine_params(dir: &Path) -> Result<Option<machine::MachineParams>, LoadError> {
    for name in ["贴片机运行参数.txt", "machine-params.txt"] {
        if let Some(text) = read_text(dir, name)? {
            return Ok(Some(machine::parse(&text)));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn physical_config_reflects_the_owners_statement_not_the_file_capacity() {
        assert_eq!(machine_config::HEADS, 8);
        assert_eq!(machine_config::FEEDERS, 80);
    }

    #[test]
    fn a_missing_directory_yields_all_none_not_an_error() {
        let files = load_dir("/nonexistent-smt-dir-xyz").expect("absent files are tolerated");
        assert_eq!(files.feeders, None);
        assert_eq!(files.machine, None);
    }
}
