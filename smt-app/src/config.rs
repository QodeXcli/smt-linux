//! Application configuration, loaded from a TOML file.
//!
//! Everything here is a *path or a number the operator owns*. The app invents none of
//! them: motion limits, Z heights, and dwell times are all things that must be measured
//! on the machine, so their absence or an obviously-placeholder value is reported, never
//! silently defaulted. The one default the app does supply is `dry_run = true` — the
//! safe direction to be wrong in on a machine whose only stop that does not run through
//! this software needs a person to press it.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The whole configuration file.
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct AppConfig {
    /// Where the legacy parameter export lives (`fdsj.txt`, `xzsj.txt`, …).
    pub params_dir: PathBuf,
    /// The board program to run (`lswj.txt` / `tfwj.txt`).
    pub job_file: PathBuf,
    /// Serial port settings. Only consulted by a real run, never by a dry run.
    #[serde(default)]
    pub serial: SerialConfig,
    /// The pick-place cycle's tuned parameters. **All must come from the machine.**
    pub cycle: CycleConfig,
    /// Motion limits. If absent, the planner uses its non-authoritative placeholder and
    /// the plan is marked as such — it can be simulated but never run for real.
    #[serde(default)]
    pub limits: Option<LimitsConfig>,
    /// Checkpoint sampling interval, seconds.
    #[serde(default = "default_checkpoint_dt")]
    pub checkpoint_dt_s: f64,
    /// Which physical camera is which, by serial number.
    ///
    /// ⚠ Absent by default, and absence is reported rather than guessed around. See
    /// [`CamerasConfig`].
    #[serde(default)]
    pub cameras: CamerasConfig,
}

/// Which physical camera each console pane shows, by serial number.
///
/// ⚠⚠ There is deliberately no default and no fallback to enumeration order. The two
/// cameras on this machine point in **opposite directions** — one down at the board, one
/// up at the nozzle — so binding them the wrong way round inverts every placement
/// correction, and nothing downstream would refuse it: both pictures are well-formed and
/// both scales are plausible, so the gantry would simply place parts in mirrored error.
/// `CLAUDE.md`'s rule against invented calibration applies to identity as much as to
/// numbers, so an unset serial makes the pane say it is unset and list the serials it can
/// actually see. The operator reads the serial off the camera body, or out of
/// `smt mvs-probe`.
#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct CamerasConfig {
    /// Serial of the downward camera that reads PCB fiducials.
    #[serde(default)]
    pub top_mark_serial: Option<String>,
    /// Serial of the upward camera that sees the part held on the nozzle.
    #[serde(default)]
    pub bottom_component_serial: Option<String>,
}

impl CamerasConfig {
    /// The binding the MVS layer consumes.
    #[must_use]
    pub fn binding(&self) -> smt_mvs_ffi::CameraBinding {
        smt_mvs_ffi::CameraBinding {
            top_mark_serial: self.top_mark_serial.clone(),
            bottom_component_serial: self.bottom_component_serial.clone(),
        }
    }
}

/// Serial port settings for a real run.
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct SerialConfig {
    /// Device path, e.g. `/dev/ttyUSB0`.
    pub port: String,
    /// Baud rate. 115200 is what the legacy machine uses; higher is a *test*, not an
    /// assumption (see `CLAUDE.md`).
    pub baud: u32,
}

impl Default for SerialConfig {
    fn default() -> Self {
        SerialConfig { port: String::new(), baud: 115_200 }
    }
}

/// The pick-place cycle's tuned parameters, in the machine's own units.
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct CycleConfig {
    /// Safe travel height, mm.
    pub safe_z_mm: f64,
    /// Nozzle Z at the feeder pick, mm.
    pub pick_z_mm: f64,
    /// Nozzle Z at the board place, mm.
    pub place_z_mm: f64,
    /// Vacuum settle after energising, milliseconds (the package's `fzku.txt` delay).
    pub settle_ms: u64,
    /// Purge pulse at release, milliseconds. Must lie in the contract's 80–200 ms window.
    pub purge_ms: u64,
    /// `"scurve"` (default) or `"trapezoidal"`.
    #[serde(default = "default_profile")]
    pub profile: String,
}

/// Per-axis motion limits the operator asserts are *validated on the machine*.
///
/// Presence of this section is an assertion of validation; the app records who asserted
/// it in the report. Leave it out until re-measurement has produced real numbers.
#[derive(Debug, Clone, Copy, Deserialize, Serialize)]
pub struct LimitsConfig {
    /// X: max velocity (mm/s), acceleration (mm/s²), jerk (mm/s³).
    pub x: [f64; 3],
    /// Y, same units.
    pub y: [f64; 3],
    /// Z, same units.
    pub z: [f64; 3],
    /// R: deg/s, deg/s², deg/s³.
    pub r: [f64; 3],
}

fn default_checkpoint_dt() -> f64 {
    0.002
}

fn default_profile() -> String {
    "scurve".to_owned()
}

/// Why a config could not be loaded.
#[derive(Debug)]
pub enum ConfigError {
    /// The file could not be read. Carries the path, because "no such file" without
    /// saying *which* file sends an operator hunting.
    Io(PathBuf, std::io::Error),
    /// The file was not valid TOML for [`AppConfig`].
    Parse(toml::de::Error),
}

impl std::fmt::Display for ConfigError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ConfigError::Io(path, e) => write!(
                f,
                "cannot read config {}: {e}\n\
                 hint: the default is ./smt.toml — copy the example to create it:\n\
                 \tcp smt.example.toml smt.toml\n\
                 or point at one explicitly with --config <file>",
                path.display()
            ),
            ConfigError::Parse(e) => write!(f, "config is not valid: {e}"),
        }
    }
}

impl std::error::Error for ConfigError {}

impl AppConfig {
    /// Load and parse a TOML config file.
    ///
    /// # Errors
    /// [`ConfigError`] if the file is unreadable or not a valid config.
    pub fn load(path: impl AsRef<Path>) -> Result<Self, ConfigError> {
        let path = path.as_ref();
        let text =
            std::fs::read_to_string(path).map_err(|e| ConfigError::Io(path.to_path_buf(), e))?;
        toml::from_str(&text).map_err(ConfigError::Parse)
    }

    /// Parse from an in-memory TOML string (tests, and `--config-inline`).
    ///
    /// # Errors
    /// [`ConfigError::Parse`] if the text is not a valid config.
    pub fn from_toml(text: &str) -> Result<Self, ConfigError> {
        toml::from_str(text).map_err(ConfigError::Parse)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MINIMAL: &str = r#"
params_dir = "/tmp/params"
job_file = "/tmp/params/lswj.txt"

[cycle]
safe_z_mm = 0.0
pick_z_mm = 12.0
place_z_mm = 11.5
settle_ms = 60
purge_ms = 100
"#;

    #[test]
    fn minimal_config_parses_with_safe_defaults() {
        let c = AppConfig::from_toml(MINIMAL).expect("parses");
        assert_eq!(c.cycle.profile, "scurve", "S-curve is the default shape");
        assert!(c.limits.is_none(), "no limits section => placeholder, non-authoritative");
        assert_eq!(c.serial.baud, 115_200);
        assert!((c.checkpoint_dt_s - 0.002).abs() < 1e-12);
    }

    #[test]
    fn a_limits_section_is_an_explicit_assertion() {
        let text = format!(
            "{MINIMAL}\n[limits]\nx = [300.0, 3000.0, 30000.0]\ny = [300.0, 3000.0, 30000.0]\nz = [50.0, 500.0, 5000.0]\nr = [720.0, 7200.0, 72000.0]\n"
        );
        let c = AppConfig::from_toml(&text).expect("parses");
        let l = c.limits.expect("limits present");
        assert_eq!(l.x[0], 300.0);
    }

    #[test]
    fn garbage_is_a_parse_error_not_a_default() {
        assert!(matches!(AppConfig::from_toml("not = [toml"), Err(ConfigError::Parse(_))));
    }
}
