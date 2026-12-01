//! ZMotion ZMC303X driver implementing [`ZmcGantryMotion`] over `ZMC_Execute` BASIC
//! commands (library: `libzmotion.so` on Linux, `zmotion.dll` on Windows).
//!
//! # Axis map — from the fitted controller program (`autorun.bas`, ZMC303X V4.34)
//!
//! * Axis 0 = X (head), axis 1 = Y1 (master gantry), axis 2 = Y2 (slave gantry).
//! * `UNITS = 1` with `500 pulses/mm` (the program's own comment: Delta `P1-44=128`,
//!   `P1-45=1`). The millimetre→pulse scale is therefore `500`, taken from the fitted
//!   program — **ruler-verified by the owner on the machine 2026-11-29** (moves
//!   commanded and measured with a ruler; axis directions also verified).
//! * Y2 follows Y1 through the controller's FPGA `CONNECT(-1, Y1)` lock, so the
//!   driver commands axes 0 and 1 only, and Y2 needs no separate move.
//!
//! # ⚠ Dual-Y skew — the sign matters
//!
//! Because the lock ratio is **−1**, the slave's measured position is the *negation*
//! of the master's when the gantry is square: `MPOS(2) ≈ −MPOS(1)`. The skew metric
//! is therefore `|MPOS(1) − y2_sign · MPOS(2)|` with `y2_sign = −1`, i.e.
//! `|MPOS(1) + MPOS(2)|`. A naive `|MPOS(1) − MPOS(2)|` would read roughly twice
//! the Y position as "skew" and trip on the first move. `y2_sign` is configurable
//! (`ZmcConfig`) in case the lock is ever reconfigured.
//!
//! # ⚠ Skew baseline — the sum is only meaningful against homing
//!
//! The raw sum is only zero when both encoders are zeroed (or exactly opposite)
//! after homing. If `autorun.bas` only zeroes `MPOS(1)`, the raw sum is non-zero
//! from the first move and a raw monitor false-alarms. [`SkewMonitor`] therefore
//! records a **baseline** — the sum at connect, re-recorded after every homing
//! ([`ZmcDriver::record_skew_baseline`]) — and monitors the *change* since then:
//! `|sum_now − baseline|`. A baseline that is itself past the limit after homing
//! means the homing did not leave the gantry square, and is reported, not hidden.
//! ⚠ The connect-time baseline is only valid until the next homing: homing moves
//! the encoders, so the baseline must be re-recorded after it.
//!
//! # ⚠ Safety residuals
//!
//! This driver commands real motion. `RAPIDSTOP` is a *software* stop over one
//! Ethernet link — it is not the physical E-stop, which remains the only stop that
//! reaches every controller unconditionally (single-channel, unmonitored, needs a
//! person's hand). A move that does not settle, or a skew past the limit, stops the
//! gantry with `RAPIDSTOP` and reports the fault rather than proceeding.

use std::ffi::{c_char, c_void, CString};
use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use libloading::Library;
use smt_link::topology::ZmcGantryMotion;

use crate::sys::{load_library, ZmcApi, ZMC_DEFAULT_IP, ZMC_RESPONSE_LEN};

/// Axis numbers in the fitted `autorun.bas` program.
const X_AXIS: u32 = 0;
/// Master gantry axis.
const Y1_AXIS: u32 = 1;
/// Slave gantry axis (FPGA-locked to Y1, never commanded directly).
const Y2_AXIS: u32 = 2;

/// Pulses per millimetre, from `autorun.bas` (`UNITS = 1`, "500 pulses/mm").
/// Ruler-verified by the owner on the machine 2026-11-29 (moves commanded and
/// measured with a ruler; axis directions also verified).
pub const DEFAULT_PULSES_PER_MM: f64 = 500.0;

/// Default dual-Y skew trip limit, pulses (2 mm at 500 pulses/mm).
/// ⚠ An unvalidated default: no threshold has been chosen or measured for this
/// machine. Tune it on the machine; a too-tight limit trips on every move, a
/// too-loose one lets the gantry rack.
pub const DEFAULT_SKEW_LIMIT_PULSES: i64 = 1000;

/// Default settle tolerance, pulses (0.01 mm at 500 pulses/mm).
pub const DEFAULT_SETTLE_TOL_PULSES: i64 = 5;

/// Driver configuration. All values are documented where they come from; none is
/// a measured fact about this machine except the axis numbers and the controller IP.
#[derive(Debug, Clone)]
pub struct ZmcConfig {
    /// Controller address (default `192.168.0.11`, `query-zmc.ps1`).
    pub ip: Ipv4Addr,
    /// Millimetre→pulse scale (default 500, `autorun.bas` — ruler-verified by the
    /// owner on the machine 2026-11-29).
    pub pulses_per_mm: f64,
    /// Dual-Y skew trip limit, pulses (default 1000 — unvalidated, tune on-machine).
    pub skew_limit_pulses: i64,
    /// Sign of the Y2 lock ratio (default −1, `autorun.bas` `CONNECT(-1, Y1)`).
    pub y2_sign: i32,
    /// Settle tolerance, pulses (default 5).
    pub settle_tol_pulses: i64,
    /// Maximum time to wait for a move to settle (default 30 s).
    pub move_timeout: Duration,
    /// Poll interval while waiting for a settle (default 50 ms).
    pub poll_interval: Duration,
}

impl Default for ZmcConfig {
    fn default() -> Self {
        Self {
            ip: ZMC_DEFAULT_IP.parse().expect("hard-coded default IP is valid"),
            pulses_per_mm: DEFAULT_PULSES_PER_MM,
            skew_limit_pulses: DEFAULT_SKEW_LIMIT_PULSES,
            y2_sign: -1,
            settle_tol_pulses: DEFAULT_SETTLE_TOL_PULSES,
            move_timeout: Duration::from_secs(30),
            poll_interval: Duration::from_millis(50),
        }
    }
}

/// Why the ZMC driver could not connect, move, or stop.
#[derive(Debug)]
pub enum ZmcError {
    /// The ZMotion library was not found at any searched path, or a symbol was
    /// missing. Install the ZMotion SDK on the machine host and point
    /// `ZMOTION_LIB_PATH` at the library when it lives outside the default
    /// search paths (Linux: `/usr/local/lib/libzmotion.so` et al.; Windows:
    /// `zmotion.dll` on `PATH` or next to the binary).
    SdkNotFound(String),
    /// `ZMC_OpenEth` failed: (IP, return code).
    OpenFailed(String, i32),
    /// `ZMC_Execute` failed: (command, return code).
    ExecuteFailed(String, i32),
    /// The controller answered a query with text that does not parse: (command, reply).
    BadReply(String, String),
    /// Dual-Y skew passed the limit mid-move; the gantry was rapid-stopped.
    /// The skew that tripped is the **relative** skew (change since the recorded
    /// baseline); the raw sum and the baseline are carried so the operator can
    /// tell a racked gantry from a stale baseline.
    SkewExceeded {
        /// Measured *relative* skew `|raw − baseline|`, pulses.
        skew_pulses: i64,
        /// Raw skew `|MPOS(Y1) − y2_sign · MPOS(Y2)|` at the trip, pulses.
        raw_skew_pulses: i64,
        /// The baseline the relative skew was measured against, pulses.
        baseline_pulses: Option<i64>,
        /// Configured limit, pulses.
        limit_pulses: i64,
    },
    /// The move did not settle within the timeout; the gantry was rapid-stopped.
    MoveTimeout {
        /// Target `(MPOS X, MPOS Y1)`, pulses.
        target: (i64, i64),
        /// Last read `(MPOS X, MPOS Y1, MPOS Y2)`, pulses.
        last: (i64, i64, i64),
    },
    /// A parameter was invalid before any SDK call was made.
    InvalidParameter(&'static str),
}

impl std::fmt::Display for ZmcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::SdkNotFound(e) => write!(f, "ZMotion SDK not found: {e}"),
            Self::OpenFailed(ip, code) => {
                write!(f, "ZMC_OpenEth({ip}) failed with code {code}")
            }
            Self::ExecuteFailed(cmd, code) => {
                write!(f, "ZMC_Execute({cmd:?}) failed with code {code}")
            }
            Self::BadReply(cmd, reply) => {
                write!(f, "controller reply to {cmd:?} did not parse: {reply:?}")
            }
            Self::SkewExceeded { skew_pulses, raw_skew_pulses, baseline_pulses, limit_pulses } => {
                write!(
                    f,
                    "dual-Y skew {skew_pulses} pulses (raw {raw_skew_pulses}, baseline {baseline_pulses:?}) exceeds limit {limit_pulses}; gantry rapid-stopped"
                )
            }
            Self::MoveTimeout { target, last } => write!(
                f,
                "move to {target:?} did not settle in time (last MPOS {last:?}); gantry rapid-stopped"
            ),
            Self::InvalidParameter(e) => write!(f, "invalid parameter: {e}"),
        }
    }
}

impl std::error::Error for ZmcError {}

/// A loaded ZMotion library (`libzmotion.so` / `zmotion.dll`) with every entry
/// point resolved.
struct ZmcLibrary {
    /// Owns the `dlopen` handle (kept alive for the function pointers).
    _lib: Library,
    /// Resolved entry points.
    api: ZmcApi,
}

impl ZmcLibrary {
    /// Load the SDK and resolve the API.
    ///
    /// # Errors
    /// [`ZmcError::SdkNotFound`] when the library or any symbol is missing.
    fn load() -> Result<Arc<Self>, ZmcError> {
        let (lib, api) = load_library().map_err(|e| {
            ZmcError::SdkNotFound(format!(
                "{e}; searched: {}",
                crate::sys::sdk_search_paths()
                    .iter()
                    .map(|p| p.display().to_string())
                    .collect::<Vec<_>>()
                    .join(", ")
            ))
        })?;
        Ok(Arc::new(Self { _lib: lib, api }))
    }
}

/// The ZMC303X motion controller (X, Y1, Y2) over `libzmotion.so`.
///
/// `Send + Sync` as [`ZmcGantryMotion`] requires: the raw handle lives behind a
/// `Mutex` (all `ZMC_Execute` calls are serialised — the controller executes BASIC
/// lines in order, and concurrent calls could interleave replies), and the library
/// is reference-counted in an `Arc`.
pub struct ZmcDriver {
    /// Loaded SDK (kept alive for the whole driver lifetime).
    lib: Arc<ZmcLibrary>,
    /// Opaque controller handle (`void*`), serialised by the mutex.
    handle: Mutex<*mut c_void>,
    /// Driver configuration.
    config: ZmcConfig,
    /// Dual-Y skew monitor, baselined at connect and re-recorded after homing.
    skew: Mutex<SkewMonitor>,
}

// SAFETY: the raw controller handle is only ever touched while holding the
// `handle` mutex, which serialises every `ZMC_Execute` call; the library is
// reference-counted in the `Arc`, so the handle can never outlive it.
// (`*mut c_void` is not `Send`/`Sync` on its own because `c_void` is an extern
// type.)
unsafe impl Send for ZmcDriver {}
unsafe impl Sync for ZmcDriver {}

impl ZmcDriver {
    /// Open the controller at `config.ip` and verify it answers.
    ///
    /// # Errors
    /// [`ZmcError`] when the SDK is missing, the controller does not answer, or the
    /// axis query does not parse.
    pub fn open(config: ZmcConfig) -> Result<Self, ZmcError> {
        let lib = ZmcLibrary::load()?;
        let ip = config.ip.to_string();
        let ip_c =
            CString::new(ip.clone()).map_err(|_| ZmcError::InvalidParameter("controller IP"))?;
        let mut handle: *mut c_void = std::ptr::null_mut();
        let ret = unsafe { (lib.api.open_eth)(ip_c.as_ptr(), &mut handle) };
        if ret != 0 || handle.is_null() {
            return Err(ZmcError::OpenFailed(ip, ret));
        }
        let monitor = SkewMonitor::new(config.skew_limit_pulses, config.y2_sign);
        let driver = Self { lib, handle: Mutex::new(handle), config, skew: Mutex::new(monitor) };
        // Fail fast: prove the link and the axis map before any motion is possible,
        // and record the connect-time skew baseline from the same read.
        // ⚠ This baseline is only valid until the next homing — homing moves the
        // encoders, so call `record_skew_baseline` after every homing.
        let (_, y1, y2) = driver.mpos()?;
        if let Ok(mut monitor) = driver.skew.lock() {
            monitor.record_baseline(y1, y2);
        }
        Ok(driver)
    }

    /// Execute one BASIC line and return the controller's reply, trimmed.
    ///
    /// # Errors
    /// [`ZmcError::ExecuteFailed`] on a non-zero return, [`ZmcError::BadReply`] if
    /// the reply is not valid text.
    pub fn execute(&self, command: &str, timeout_ms: u32) -> Result<String, ZmcError> {
        let cmd = CString::new(command)
            .map_err(|_| ZmcError::InvalidParameter("command contains NUL"))?;
        let mut response = vec![0u8; ZMC_RESPONSE_LEN as usize];
        let handle = self
            .handle
            .lock()
            .map_err(|_| ZmcError::InvalidParameter("ZMC handle mutex poisoned"))?;
        let ret = unsafe {
            (self.lib.api.execute)(
                *handle,
                cmd.as_ptr(),
                timeout_ms,
                response.as_mut_ptr().cast::<c_char>(),
                ZMC_RESPONSE_LEN,
            )
        };
        if ret != 0 {
            return Err(ZmcError::ExecuteFailed(command.to_owned(), ret));
        }
        let end = response.iter().position(|&b| b == 0).unwrap_or(response.len());
        let bytes = response.get(..end).unwrap_or(&[]);
        String::from_utf8(bytes.to_vec())
            .map(|s| s.trim().to_owned())
            .map_err(|_| ZmcError::BadReply(command.to_owned(), "<non-UTF8 reply>".to_owned()))
    }

    /// Read the measured positions `(MPOS X, MPOS Y1, MPOS Y2)`, pulses.
    ///
    /// # Errors
    /// [`ZmcError`] on a failed query or an unparsable reply.
    pub fn mpos(&self) -> Result<(i64, i64, i64), ZmcError> {
        let cmd = format!("?MPOS({X_AXIS}), MPOS({Y1_AXIS}), MPOS({Y2_AXIS})");
        let reply = self.execute(&cmd, 1000)?;
        parse_mpos_reply(&reply).ok_or(ZmcError::BadReply(cmd, reply))
    }

    /// Current dual-Y skew `|MPOS(Y1) − y2_sign · MPOS(Y2)|`, pulses.
    ///
    /// With the fitted lock (`y2_sign = −1`) this is `|MPOS(1) + MPOS(2)|`.
    /// ⚠ This is the **raw** sum. It is a diagnostic; the move monitor watches
    /// the *relative* skew instead — see [`Self::relative_skew_pulses`].
    ///
    /// # Errors
    /// [`ZmcError`] on a failed query or an unparsable reply.
    pub fn skew_pulses(&self) -> Result<i64, ZmcError> {
        let (_, y1, y2) = self.mpos()?;
        Ok(skew(y1, y2, self.config.y2_sign))
    }

    /// Current dual-Y skew **relative to the recorded baseline**, pulses:
    /// `|raw − baseline|`. This is what the move monitor trips on.
    ///
    /// # Errors
    /// [`ZmcError`] on a failed query or an unparsable reply.
    pub fn relative_skew_pulses(&self) -> Result<i64, ZmcError> {
        let (_, y1, y2) = self.mpos()?;
        Ok(self.relative_skew(y1, y2))
    }

    /// Relative skew for one `MPOS` read, via the monitor (raw fallback when no
    /// baseline has been recorded yet).
    fn relative_skew(&self, y1: i64, y2: i64) -> i64 {
        self.skew
            .lock()
            .map(|m| m.relative_skew(y1, y2).unwrap_or_else(|| m.raw_skew(y1, y2)))
            .unwrap_or_else(|_| skew(y1, y2, self.config.y2_sign))
    }

    /// Re-record the skew baseline from a fresh `MPOS` read. Call this **after
    /// every homing** — homing moves the encoders, so the connect-time baseline
    /// is stale from then on.
    ///
    /// Returns the baseline and whether it is itself abnormal (`|baseline| >
    /// limit`): a non-zero baseline after homing means the homing did not leave
    /// the gantry square (or did not zero both encoders) and the operator should
    /// investigate before trusting the monitor.
    ///
    /// # Errors
    /// [`ZmcError`] on a failed query or an unparsable reply.
    pub fn record_skew_baseline(&self) -> Result<SkewBaseline, ZmcError> {
        let (_, y1, y2) = self.mpos()?;
        let mut monitor =
            self.skew.lock().map_err(|_| ZmcError::InvalidParameter("ZMC skew mutex poisoned"))?;
        let abnormal = monitor.record_baseline(y1, y2);
        let baseline_pulses =
            monitor.baseline().unwrap_or_else(|| skew(y1, y2, self.config.y2_sign));
        Ok(SkewBaseline { baseline_pulses, abnormal })
    }

    /// The currently recorded skew baseline, pulses, if any.
    #[must_use]
    pub fn skew_baseline(&self) -> Option<i64> {
        self.skew.lock().map(|m| m.baseline()).unwrap_or(None)
    }

    /// `true` when the recorded baseline is itself past the limit — the homing
    /// did not leave the gantry square. `false` when no baseline is recorded.
    #[must_use]
    pub fn skew_baseline_abnormal(&self) -> bool {
        self.skew_baseline().is_some_and(|b| b.abs() > self.config.skew_limit_pulses)
    }

    /// The configured controller IP.
    #[must_use]
    pub fn ip(&self) -> Ipv4Addr {
        self.config.ip
    }
}

/// Dual-Y skew in pulses: `|y1 − y2_sign · y2|`.
#[must_use]
pub const fn skew(y1: i64, y2: i64, y2_sign: i32) -> i64 {
    (y1 - y2_sign as i64 * y2).abs()
}

/// The result of (re-)recording a skew baseline after homing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SkewBaseline {
    /// The recorded baseline sum `MPOS(Y1) − y2_sign · MPOS(Y2)`, pulses.
    pub baseline_pulses: i64,
    /// `true` when `|baseline| > limit` — the homing did not leave the gantry
    /// square (or did not zero both encoders). Investigate before trusting the
    /// monitor; do not silently re-zero around it.
    pub abnormal: bool,
}

/// Dual-Y skew monitor: measures skew **relative to a baseline** recorded at
/// connect / homing, not the raw encoder sum.
///
/// The fitted lock ratio is −1, so the raw skew is the signed sum
/// `MPOS(Y1) + MPOS(Y2)` — but that sum is only zero when both encoders are
/// zeroed (or exactly opposite) after homing. If `autorun.bas` only zeroes
/// `MPOS(1)`, the raw sum is non-zero from the first move and a raw monitor
/// false-alarms. The baseline records that homing sum; the monitor then watches
/// the *change* since homing: `|sum_now − baseline|`.
///
/// Pure and hardware-free: the driver holds one behind a `Mutex` and feeds it
/// live `MPOS` reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SkewMonitor {
    /// The homing sum, or `None` until a baseline is recorded.
    baseline_pulses: Option<i64>,
    /// Trip limit on the *relative* skew, pulses.
    limit_pulses: i64,
    /// Sign of the Y2 lock ratio (−1 fitted).
    y2_sign: i32,
}

impl SkewMonitor {
    /// Build a monitor with no baseline yet. Nothing is `exceeded` on a raw
    /// reading alone until [`Self::record_baseline`] is called — see
    /// [`Self::exceeded`] for the fail-safe.
    #[must_use]
    pub const fn new(limit_pulses: i64, y2_sign: i32) -> Self {
        Self { baseline_pulses: None, limit_pulses, y2_sign }
    }

    /// The trip limit on the relative skew, pulses.
    #[must_use]
    pub const fn limit_pulses(self) -> i64 {
        self.limit_pulses
    }

    /// The recorded baseline, or `None` until one is recorded.
    #[must_use]
    pub const fn baseline(self) -> Option<i64> {
        self.baseline_pulses
    }

    /// Raw skew for one `MPOS` read: `|y1 − y2_sign · y2|`.
    #[must_use]
    pub const fn raw_skew(self, y1: i64, y2: i64) -> i64 {
        skew(y1, y2, self.y2_sign)
    }

    /// Record the baseline from a fresh `MPOS` read. Returns `true` when the
    /// baseline itself is abnormal (`|baseline| > limit`) — the homing did not
    /// leave the gantry square, or the homing did not zero both encoders.
    /// The baseline is recorded either way: an abnormal baseline is a fact to
    /// report, not a reason to refuse to monitor.
    pub fn record_baseline(&mut self, y1: i64, y2: i64) -> bool {
        let baseline = self.raw_skew(y1, y2);
        self.baseline_pulses = Some(baseline);
        baseline.abs() > self.limit_pulses
    }

    /// Relative skew `|raw − baseline|` for one `MPOS` read, or `None` until a
    /// baseline is recorded.
    #[must_use]
    pub fn relative_skew(self, y1: i64, y2: i64) -> Option<i64> {
        self.baseline_pulses.map(|b| (self.raw_skew(y1, y2) - b).abs())
    }

    /// `true` when the relative skew exceeds the limit. With no baseline
    /// recorded yet, falls back to the **raw** skew (fail-safe: a gantry that
    /// is already badly racked still trips, at the cost of a possible
    /// false alarm before the first homing).
    #[must_use]
    pub fn exceeded(self, y1: i64, y2: i64) -> bool {
        match self.relative_skew(y1, y2) {
            Some(relative) => relative > self.limit_pulses,
            None => self.raw_skew(y1, y2) > self.limit_pulses,
        }
    }
}

/// Parse a `?MPOS(0), MPOS(1), MPOS(2)` reply such as `"1000,2000,-2000"`.
///
/// The controller prints positions as BASIC numbers, so floats (`"1000.0"`) are
/// accepted and rounded to whole pulses.
///
/// ⚠ Separator: the fitted ZMC303X separates the three values with TAB
/// (`"-283850\t66300\t-66300"`, observed on the host 2026-12-01 — the
/// comma-only split rejected it and blocked `camera-service` startup), not
/// commas. The parser therefore splits on commas and any ASCII whitespace,
/// and tolerates trailing CR/LF.
fn parse_mpos_reply(reply: &str) -> Option<(i64, i64, i64)> {
    // Normalise commas to spaces first so one split covers comma, space, and
    // tab separators (and any run of them); `split_whitespace` also drops
    // leading/trailing CR/LF.
    let normalised = reply.replace(',', " ");
    let mut parts = normalised.split_whitespace();
    let parse = |s: Option<&str>| -> Option<i64> {
        let v: f64 = s?.trim().parse().ok()?;
        if !v.is_finite() {
            return None;
        }
        Some(v.round() as i64)
    };
    let x = parse(parts.next())?;
    let y1 = parse(parts.next())?;
    let y2 = parse(parts.next())?;
    if parts.next().is_some() {
        return None;
    }
    Some((x, y1, y2))
}

impl ZmcGantryMotion for ZmcDriver {
    fn move_xy_rel_mm(&self, dx_mm: f64, dy_mm: f64) -> Result<(), String> {
        self.move_xy_rel(dx_mm, dy_mm).map_err(|e| e.to_string())
    }

    fn position_mm(&self) -> Result<(f64, f64), String> {
        let (x, y1, _y2) = self.mpos().map_err(|e| e.to_string())?;
        Ok((x as f64 / self.config.pulses_per_mm, y1 as f64 / self.config.pulses_per_mm))
    }

    fn rapid_stop(&self) -> Result<(), String> {
        self.execute("RAPIDSTOP", 1000).map(|_| ()).map_err(|e| e.to_string())
    }
}

impl ZmcDriver {
    /// Relative XY move with settle polling and dual-Y skew monitoring.
    fn move_xy_rel(&self, dx_mm: f64, dy_mm: f64) -> Result<(), ZmcError> {
        if !dx_mm.is_finite() || !dy_mm.is_finite() {
            return Err(ZmcError::InvalidParameter("move distances must be finite"));
        }
        #[allow(clippy::cast_possible_truncation)]
        let dx_pulses = (dx_mm * self.config.pulses_per_mm).round() as i64;
        #[allow(clippy::cast_possible_truncation)]
        let dy_pulses = (dy_mm * self.config.pulses_per_mm).round() as i64;
        if dx_pulses == 0 && dy_pulses == 0 {
            return Ok(());
        }
        if dx_pulses.abs() > i32::MAX as i64 || dy_pulses.abs() > i32::MAX as i64 {
            return Err(ZmcError::InvalidParameter("move distance exceeds i32 pulses"));
        }

        let (x0, y1_0, y2_0) = self.mpos()?;
        // Trip on the skew *relative to the baseline* (change since connect /
        // homing), not the raw sum — the raw sum is non-zero from the first move
        // when homing did not zero both encoders.
        let raw0 = skew(y1_0, y2_0, self.config.y2_sign);
        let relative0 = self.relative_skew(y1_0, y2_0);
        if relative0 > self.config.skew_limit_pulses {
            return Err(ZmcError::SkewExceeded {
                skew_pulses: relative0,
                raw_skew_pulses: raw0,
                baseline_pulses: self.skew_baseline(),
                limit_pulses: self.config.skew_limit_pulses,
            });
        }
        let target = (x0 + dx_pulses, y1_0 + dy_pulses);

        // Coordinated relative move on the base axes (Y2 follows via the FPGA lock).
        // `BASE` persists across `ZMC_Execute` calls on the controller; the settle
        // poll below proves the move happened and catches it if it did not.
        self.execute(&format!("BASE({X_AXIS},{Y1_AXIS})"), 1000)?;
        self.execute(&format!("MOVE({dx_pulses},{dy_pulses})"), 1000)?;

        let deadline = Instant::now() + self.config.move_timeout;
        loop {
            let (x, y1, y2) = self.mpos()?;
            let raw = skew(y1, y2, self.config.y2_sign);
            let relative = self.relative_skew(y1, y2);
            if relative > self.config.skew_limit_pulses {
                let _ = self.rapid_stop();
                return Err(ZmcError::SkewExceeded {
                    skew_pulses: relative,
                    raw_skew_pulses: raw,
                    baseline_pulses: self.skew_baseline(),
                    limit_pulses: self.config.skew_limit_pulses,
                });
            }
            if (x - target.0).abs() <= self.config.settle_tol_pulses
                && (y1 - target.1).abs() <= self.config.settle_tol_pulses
            {
                return Ok(());
            }
            if Instant::now() >= deadline {
                let _ = self.rapid_stop();
                return Err(ZmcError::MoveTimeout { target, last: (x, y1, y2) });
            }
            std::thread::sleep(self.config.poll_interval);
        }
    }
}

impl Drop for ZmcDriver {
    fn drop(&mut self) {
        // Best-effort close; never panic from Drop.
        if let Ok(handle) = self.handle.lock() {
            if !handle.is_null() {
                unsafe {
                    (self.lib.api.close)(*handle);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mpos_reply_parses() {
        assert_eq!(parse_mpos_reply("1000,2000,-2000"), Some((1000, 2000, -2000)));
        assert_eq!(parse_mpos_reply("1000.0, 2000.5, -1999.5"), Some((1000, 2001, -2000)));
        assert_eq!(parse_mpos_reply("  0 , 0 , 0\r\n"), Some((0, 0, 0)));
        // Host evidence 2026-12-01: the fitted ZMC303X separates with TAB.
        assert_eq!(parse_mpos_reply("-283850\t66300\t-66300"), Some((-283850, 66300, -66300)));
        assert_eq!(parse_mpos_reply("-283850\t66300\t-66300\r\n"), Some((-283850, 66300, -66300)));
        assert_eq!(parse_mpos_reply("1000 2000 -2000"), Some((1000, 2000, -2000)));
        assert_eq!(parse_mpos_reply("1000,\t2000,\t-2000"), Some((1000, 2000, -2000)));
        assert_eq!(parse_mpos_reply("1000,2000"), None);
        assert_eq!(parse_mpos_reply("1000,2000,-2000,0"), None);
        assert_eq!(parse_mpos_reply("1000\t2000"), None);
        assert_eq!(parse_mpos_reply("1000\t2000\t-2000\t0"), None);
        assert_eq!(parse_mpos_reply("abc,2000,-2000"), None);
        assert_eq!(parse_mpos_reply(""), None);
    }

    #[test]
    fn skew_uses_the_lock_sign() {
        // Fitted lock: Y2 = −Y1, so a square gantry has skew 0 under the sum.
        assert_eq!(skew(1000, -1000, -1), 0);
        assert_eq!(skew(1000, -900, -1), 100);
        // Host reply 2026-12-01: MPOS(1) = 66300, MPOS(2) = −66300 — skew 0.
        assert_eq!(skew(66300, -66300, -1), 0);
        // The naive difference would read 2000 here — twice the Y position — and
        // trip on the first move. That is why the sign is configurable, default −1.
        assert_eq!(skew(1000, -1000, 1), 2000);
        assert_eq!(skew(1000, 1000, 1), 0);
    }

    #[test]
    fn mm_to_pulses_uses_the_fitted_scale() {
        let cfg = ZmcConfig::default();
        assert_eq!(cfg.pulses_per_mm, 500.0);
        assert_eq!((10.0 * cfg.pulses_per_mm).round() as i64, 5000);
        assert_eq!(cfg.y2_sign, -1);
        assert_eq!(cfg.ip.to_string(), "192.168.0.11");
    }

    #[test]
    fn skew_monitor_measures_change_since_baseline() {
        // The homing trap: autorun.bas zeroes only MPOS(1), so the gantry sits
        // at Y1 = 0, Y2 = 500 after homing — a raw sum of 500 that is NOT racking.
        let mut monitor = SkewMonitor::new(1000, -1);
        assert_eq!(monitor.baseline(), None);
        assert_eq!(monitor.relative_skew(0, 500), None);
        // Recording the baseline at homing must not flag it as abnormal, and the
        // same reading afterwards must read as zero relative skew.
        assert!(!monitor.record_baseline(0, 500));
        assert_eq!(monitor.baseline(), Some(500));
        assert_eq!(monitor.relative_skew(0, 500), Some(0));
        assert!(!monitor.exceeded(0, 500));
        // A real divergence of 100 pulses from the homing sum is a relative
        // skew of 100 — below the limit, not a trip.
        assert_eq!(monitor.relative_skew(0, 400), Some(100));
        assert!(!monitor.exceeded(0, 400));
        // A divergence past the limit trips, and the raw sum (500) alone would
        // never have told the two apart.
        assert_eq!(monitor.relative_skew(0, -1600), Some(1100));
        assert!(monitor.exceeded(0, -1600));
    }

    #[test]
    fn skew_monitor_flags_an_abnormal_baseline() {
        let mut monitor = SkewMonitor::new(1000, -1);
        // Homing left the gantry badly racked (or did not zero either encoder):
        // the baseline itself is past the limit. It is recorded (a fact to
        // report) and flagged.
        assert!(monitor.record_baseline(0, -1500));
        assert_eq!(monitor.baseline(), Some(1500));
        // The same reading now reads as zero *relative* skew — the monitor
        // watches change, so the operator must see the abnormal flag, not the
        // relative zero. That is why `record_skew_baseline` returns it.
        assert_eq!(monitor.relative_skew(0, -1500), Some(0));
    }

    #[test]
    fn skew_monitor_without_baseline_falls_back_to_raw() {
        let monitor = SkewMonitor::new(1000, -1);
        // No baseline yet: fail-safe is the raw skew, so a badly racked gantry
        // still trips before the first homing.
        assert!(monitor.exceeded(0, -1500));
        assert!(!monitor.exceeded(0, 500));
    }

    #[test]
    fn sdk_missing_is_loud() {
        // No ZMotion SDK on this host: opening must fail with the searched paths
        // named, never silently, never with a half-opened driver.
        let err = match ZmcDriver::open(ZmcConfig::default()) {
            Ok(_) => panic!("opened a ZMC driver with no SDK present"),
            Err(e) => e,
        };
        let msg = err.to_string();
        assert!(msg.contains("ZMotion SDK not found"), "{msg}");
        assert!(msg.contains("libzmotion.so"), "{msg}");
    }
}
