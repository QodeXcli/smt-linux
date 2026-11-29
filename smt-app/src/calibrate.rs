//! `smt calibrate`: feeder↔nozzle calibration on the machine host.
//!
//! The teach commands move real hardware and need the vendor SDKs
//! (`--features mvs-ffi,zmc-ffi`); `diagnose` and `apply` need only the job
//! file and the store, and run anywhere.
//!
//! # What each command does
//!
//! * `diagnose` — one line per (feeder, head) pair the job needs, with its
//!   calibration state. No hardware.
//! * `apply` — plan the job, apply the store, print the calibrated sequence
//!   (or `REFUSED` per step). No hardware, no motion.
//! * `teach-feeder` — measure one feeder's pick point with the top camera
//!   and record the correction.
//! * `teach-depth` — teach one (feeder, head) pick depth, verified by the
//!   bottom-camera tip check (the vacuum-switch link path is not decoded yet,
//!   so the teach runs camera-only and says so).
//!
//! # ⚠ Before any teach
//!
//! * The machine is homed, by the operator, by their own procedure. The CLI
//!   records the skew baseline at connect and warns when it is abnormal.
//! * The Z soft limits (`--z-min-steps` / `--z-max-steps`) are the
//!   operator-measured safe envelope — there is no default, because the head
//!   board enforces no travel limit and a guessed limit is worse than none.
//! * The top-camera scale (`--top-px-mm`) is the operator-measured or
//!   nine-point-calibrated millimetres per pixel. The camera is assumed
//!   mounted with image +x → machine +X and image +y → machine +Y; if the
//!   measured deltas come out mirrored, re-run with `--top-flip-x` /
//!   `--top-flip-y` (verify with a jog test first: move +10 mm in X and
//!   check the part moves the right way in the image).
//! * A part stays on the nozzle after a successful depth teach. There is no
//!   reject station yet: the operator clears it before the next teach or run.

use std::path::Path;

#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
use std::net::Ipv4Addr;
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
use std::path::PathBuf;
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
use std::time::Duration;

use smt_calibration::{apply_calibration, diagnose, CalibrationStore};
use smt_job::job::JobPlan;

use crate::pipeline::{sequence, Strategy};

/// Load and parse a job file.
fn load_job(job_path: &Path) -> Result<JobPlan, String> {
    let bytes = std::fs::read(job_path)
        .map_err(|e| format!("cannot read job {}: {e}", job_path.display()))?;
    JobPlan::parse(&bytes).map_err(|e| format!("cannot parse job {}: {e}", job_path.display()))
}

/// Open (or create) the calibration store.
fn open_store(store_path: &Path) -> Result<CalibrationStore, String> {
    CalibrationStore::open(store_path).map_err(|e| e.to_string())
}

/// Current Unix time in milliseconds, for the records.
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
fn now_unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// Print the calibration diagnosis for a job: one line per (feeder, head).
///
/// # Errors
/// The job file or the store cannot be read.
pub fn diagnose_cmd(job_path: &Path, store_path: &Path) -> Result<(), String> {
    let job = load_job(job_path)?;
    let store = open_store(store_path)?;
    println!("store: {}", store.path().display());
    println!("note: no head bank loaded — nozzle check skipped; confirm the fitted nozzle matches the taught one");
    let diagnosis = diagnose(&job, &store, None);
    if diagnosis.is_empty() {
        println!("no (feeder, head) pairs in this job");
        return Ok(());
    }
    println!("{:>6} {:>4} {:<10} {:<8} status", "feeder", "head", "part", "package");
    for d in &diagnosis {
        println!("{:>6} {:>4} {:<10} {:<8} {:?}", d.feeder, d.head, d.part, d.package, d.status);
    }
    let calibrated = diagnosis
        .iter()
        .filter(|d| d.status == smt_calibration::CalibrationStatus::Calibrated)
        .count();
    println!("{calibrated} of {} pairs calibrated", diagnosis.len());
    Ok(())
}

/// Apply the store to a planned sequence and print it, one line per step.
///
/// # Errors
/// The job file or the store cannot be read.
pub fn apply_cmd(job_path: &Path, store_path: &Path, strategy: Strategy) -> Result<(), String> {
    let job = load_job(job_path)?;
    let store = open_store(store_path)?;
    let seq = sequence(&job, strategy);
    let calibrated = apply_calibration(&job, seq, &store, None);
    println!("store: {}", store.path().display());
    println!("note: no head bank loaded — nozzle check skipped; confirm the fitted nozzle matches the taught one");
    for step in &calibrated.steps {
        match (step.pick_x_mm, step.pick_y_mm, step.pick_z_steps) {
            (Some(x), Some(y), Some(z)) => println!(
                "{} feeder {} head {} pick ({:.2}, {:.2}) z {}",
                step.refdes, step.feeder, step.nozzle, x, y, z
            ),
            _ => println!(
                "{} feeder {} head {} REFUSED (uncalibrated — not run on stale coordinates)",
                step.refdes, step.feeder, step.nozzle
            ),
        }
    }
    let total = calibrated.steps.len();
    println!(
        "{total} steps, {} calibrated, {} refused",
        total - calibrated.refused_picks,
        calibrated.refused_picks
    );
    Ok(())
}

// ---------------------------------------------------------------------------
// Hardware teach commands (vendor SDKs; `--features mvs-ffi,zmc-ffi`).
// ---------------------------------------------------------------------------

/// Shared connection + measurement parameters for the teach commands.
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
pub struct TeachConn {
    /// The job file (feeder table).
    pub job_path: PathBuf,
    /// The calibration store file.
    pub store_path: PathBuf,
    /// Gantry board IPv4 (feeders).
    pub gantry_ip: Ipv4Addr,
    /// Head board IPv4 (Z/R/valves).
    pub head_ip: Ipv4Addr,
    /// ZMC303X IPv4 (motion).
    pub zmc_ip: Ipv4Addr,
    /// Millimetres per top-camera pixel (operator-measured or nine-point).
    /// No default: the top scale is unvalidated until measured.
    pub top_px_mm: f64,
    /// Minimum subpixel match score to accept a measurement.
    pub min_score: f64,
    /// Subpixel gradient threshold.
    pub min_gradient: f64,
    /// Parts are bright on dark tape (set false for dark parts on bright tape).
    pub bright_on_dark: bool,
    /// Image +x is mirrored against machine +X.
    pub top_flip_x: bool,
    /// Image +y is mirrored against machine +Y.
    pub top_flip_y: bool,
    /// Z soft limits, motor steps (operator-measured, required).
    pub z_min_steps: i64,
    /// Z soft limits, motor steps (operator-measured, required).
    pub z_max_steps: i64,
    /// Z backlash margin, motor steps.
    pub z_backlash_steps: i64,
    /// Z settle tolerance for the telemetry wait, motor steps.
    pub z_settle_tol_steps: i64,
    /// Z settle timeout.
    pub z_settle_timeout: Duration,
}

#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
mod hardware {
    use std::sync::Arc;
    use std::time::Instant;

    use smt_calibration::{
        teach_feeder, teach_pick_depth, FeederTeachConfig, PickDepthConfig, PickDepthTeach,
        PositionMeasurer, RouterStepAxis, RouterValves, TipChecker,
    };
    use smt_contract::pneumatic::{HeadId, NozzleId};
    use smt_contract::time::TimePoint;
    use smt_link::topology::{MachineRouter, MachineTopology};
    use smt_link::udp::{
        feeder_advance_sequence, FeederIndex, FeederKind, MachineLink, NozzleIndex,
    };
    use smt_vision::frame::{PixelCamera, Roi};
    use smt_vision::matcher::MatchOutcome;
    use smt_vision::subpixel::align_chip_subpixel;
    use smt_vision_ffi::MvsCamera;
    use smt_zmc_ffi::{ZmcConfig, ZmcDriver};

    use super::{load_job, now_unix_ms, open_store, TeachConn};

    /// The connected host: router, link, both cameras, and a clock origin.
    struct Host {
        router: MachineRouter,
        link: Arc<MachineLink>,
        top: MvsCamera,
        bottom: MvsCamera,
        origin: Instant,
    }

    /// Connect everything and record the skew baseline. The operator homes
    /// the machine first, by their own procedure; the baseline is recorded
    /// at connect and reported (an abnormal baseline warns, it does not
    /// refuse — the gantry may legitimately sit mid-travel).
    fn connect(conn: &TeachConn) -> Result<Host, String> {
        let link = Arc::new(MachineLink::connect(conn.gantry_ip, conn.head_ip).map_err(|e| {
            format!("MachineLink connect failed ({:?}/{:?}): {e}", conn.gantry_ip, conn.head_ip)
        })?);
        let zmc = Arc::new(
            ZmcDriver::open(ZmcConfig { ip: conn.zmc_ip, ..Default::default() })
                .map_err(|e| format!("ZMC303X open failed: {e}"))?,
        );
        let baseline =
            zmc.record_skew_baseline().map_err(|e| format!("skew baseline read failed: {e}"))?;
        println!(
            "skew baseline: {} pulses{}",
            baseline.baseline_pulses,
            if baseline.abnormal {
                " — ABNORMAL: past the limit after homing; the homing did not leave the gantry square (or did not zero both encoders). Investigate before trusting the skew monitor."
            } else {
                ""
            }
        );
        let router = MachineRouter::new(
            MachineTopology::ThreeControllerZmc303x,
            Arc::clone(&link),
            Some(zmc as Arc<dyn smt_link::topology::ZmcGantryMotion>),
        )
        .map_err(|e| format!("topology router failed: {e}"))?;
        let top = MvsCamera::open_top().map_err(|e| format!("top camera open failed: {e}"))?;
        let bottom =
            MvsCamera::open_bottom().map_err(|e| format!("bottom camera open failed: {e}"))?;
        Ok(Host { router, link, top, bottom, origin: Instant::now() })
    }

    /// The top camera as a pick-point measurer: subpixel chip align, converted
    /// to machine millimetres at the gantry position.
    struct TopMeasurer<'a> {
        camera: &'a mut MvsCamera,
        origin: Instant,
        px_to_mm: f64,
        flip_x: bool,
        flip_y: bool,
        min_score: f64,
        bright_on_dark: bool,
        min_gradient: f64,
    }

    impl PositionMeasurer for TopMeasurer<'_> {
        fn measure_pick_point(
            &mut self,
            feeder: u8,
            gantry_x_mm: f64,
            gantry_y_mm: f64,
        ) -> Result<(f64, f64), String> {
            let now = TimePoint::from_nanos(
                u64::try_from(self.origin.elapsed().as_nanos()).unwrap_or(u64::MAX),
            );
            let frame = self
                .camera
                .grab_fresh_frame(2, now)
                .map_err(|e| format!("top camera grab failed for feeder {feeder}: {e:?}"))?;
            let outcome = align_chip_subpixel(&frame, None, self.bright_on_dark, self.min_gradient);
            match outcome {
                MatchOutcome::Found(d) => {
                    if d.score < self.min_score {
                        return Err(format!(
                            "feeder {feeder}: part found but score {:.2} < {:.2} — not trusted",
                            d.score, self.min_score
                        ));
                    }
                    let (w, h) =
                        (f64::from(frame.handle.width_px), f64::from(frame.handle.height_px));
                    let dx_px = d.position_px.0 - w / 2.0;
                    let dy_px = d.position_px.1 - h / 2.0;
                    let dx_mm = if self.flip_x { -dx_px } else { dx_px } * self.px_to_mm;
                    let dy_mm = if self.flip_y { -dy_px } else { dy_px } * self.px_to_mm;
                    Ok((gantry_x_mm + dx_mm, gantry_y_mm + dy_mm))
                }
                MatchOutcome::NotFound => {
                    Err(format!("feeder {feeder}: no part visible in the top-camera frame"))
                }
                MatchOutcome::Error(e) => {
                    Err(format!("feeder {feeder}: top-camera match failed: {e}"))
                }
            }
        }
    }

    /// The bottom camera as a tip checker: subpixel chip align on the centre
    /// region, where the tip should be. No scale is needed — the question is
    /// only whether a part is on the tip.
    struct BottomTipChecker<'a> {
        camera: &'a mut MvsCamera,
        origin: Instant,
        min_score: f64,
        bright_on_dark: bool,
        min_gradient: f64,
    }

    impl TipChecker for BottomTipChecker<'_> {
        fn part_on_tip(&mut self, head: u8) -> Result<bool, String> {
            let now = TimePoint::from_nanos(
                u64::try_from(self.origin.elapsed().as_nanos()).unwrap_or(u64::MAX),
            );
            let frame = self
                .camera
                .grab_fresh_frame(2, now)
                .map_err(|e| format!("bottom camera grab failed for head {head}: {e:?}"))?;
            let (w, h) = (frame.handle.width_px, frame.handle.height_px);
            let roi = Roi { x: w / 4, y: h / 4, width: w / 2, height: h / 2 };
            match align_chip_subpixel(&frame, Some(roi), self.bright_on_dark, self.min_gradient) {
                MatchOutcome::Found(d) => Ok(d.score >= self.min_score),
                MatchOutcome::NotFound => Ok(false),
                MatchOutcome::Error(e) => {
                    Err(format!("head {head}: bottom-camera match failed: {e}"))
                }
            }
        }
    }

    /// The feeder advancer over the raw link: the pneumatic advance sequence
    /// to `:1000`, with the vendor's own pauses. The kind is the operator's
    /// statement per feeder — electric feeders refuse, their sequence is
    /// unknown.
    struct LinkAdvancer<'a> {
        link: &'a MachineLink,
        kind: FeederKind,
        interval: std::time::Duration,
    }

    impl smt_calibration::FeederAdvancer for LinkAdvancer<'_> {
        fn advance(&mut self, feeder: u8) -> Result<(), String> {
            let idx = FeederIndex::new(feeder)
                .ok_or_else(|| format!("feeder {feeder} outside the feeder table"))?;
            let steps =
                feeder_advance_sequence(self.kind, idx, self.interval).ok_or_else(|| {
                    format!("feeder {feeder}: electric advance sequence unknown — cannot teach")
                })?;
            for step in &steps {
                self.link
                    .send_raw(step.controller, step.payload.as_bytes())
                    .map_err(|e| format!("feeder {feeder} advance failed at {}: {e}", step.what))?;
                std::thread::sleep(step.pause);
            }
            Ok(())
        }
    }

    /// Teach one feeder's measured pick point and record it.
    ///
    /// # Errors
    /// Any refusal from the teach, or the store write.
    pub fn teach_feeder_cmd(
        conn: &TeachConn,
        feeder_no: u8,
        kind: FeederKind,
        interval: std::time::Duration,
    ) -> Result<(), String> {
        let mut host = connect(conn)?;
        let job = load_job(&conn.job_path)?;
        let slot = job
            .feeders
            .get(i64::from(feeder_no))
            .ok_or_else(|| format!("feeder {feeder_no} is not in the job's feeder table"))?;
        let mut measurer = TopMeasurer {
            camera: &mut host.top,
            origin: host.origin,
            px_to_mm: conn.top_px_mm,
            flip_x: conn.top_flip_x,
            flip_y: conn.top_flip_y,
            min_score: conn.min_score,
            bright_on_dark: conn.bright_on_dark,
            min_gradient: conn.min_gradient,
        };
        let mut advancer = LinkAdvancer { link: &host.link, kind, interval };
        let correction = teach_feeder(
            &host.router,
            &mut measurer,
            &mut advancer,
            slot,
            &FeederTeachConfig::default(),
            now_unix_ms(),
        )?;
        let mut store = open_store(&conn.store_path)?;
        store
            .record_feeder_correction(correction.clone(), "teach-feeder")
            .map_err(|e| e.to_string())?;
        println!(
            "feeder {}: delta ({:+.3}, {:+.3}) mm for {} {} — recorded in {}",
            correction.feeder,
            correction.dx_mm,
            correction.dy_mm,
            correction.part,
            correction.package,
            store.path().display()
        );
        Ok(())
    }

    /// Teach one (feeder, head) pick depth and record it. Camera-only
    /// verification: the vacuum-switch link path is not decoded yet.
    ///
    /// # Errors
    /// Any refusal from the teach, or the store write.
    #[allow(clippy::too_many_arguments)]
    pub fn teach_depth_cmd(
        conn: &TeachConn,
        feeder_no: u8,
        head_no: u8,
        nozzle_id: Option<u16>,
        camera_station: (f64, f64),
        safe_z_steps: i64,
        step_increment_steps: i64,
        max_descent_steps: i64,
        descend_sign: i32,
    ) -> Result<(), String> {
        println!("note: no vacuum probe — the switch reading is not on the link yet, so this teach verifies by the bottom-camera tip check only");
        let mut host = connect(conn)?;
        let job = load_job(&conn.job_path)?;
        let slot = job
            .feeders
            .get(i64::from(feeder_no))
            .ok_or_else(|| format!("feeder {feeder_no} is not in the job's feeder table"))?;
        let mut store = open_store(&conn.store_path)?;
        let correction = store.feeder_correction(feeder_no);
        let head =
            NozzleIndex::new(head_no).ok_or_else(|| format!("head {head_no} outside 1..=12"))?;
        let mut axis = RouterStepAxis::new(
            &host.router,
            head,
            conn.z_min_steps,
            conn.z_max_steps,
            conn.z_backlash_steps,
            conn.z_settle_tol_steps,
            conn.z_settle_timeout,
        )?;
        let mut measurer = TopMeasurer {
            camera: &mut host.top,
            origin: host.origin,
            px_to_mm: conn.top_px_mm,
            flip_x: conn.top_flip_x,
            flip_y: conn.top_flip_y,
            min_score: conn.min_score,
            bright_on_dark: conn.bright_on_dark,
            min_gradient: conn.min_gradient,
        };
        let mut tip = BottomTipChecker {
            camera: &mut host.bottom,
            origin: host.origin,
            min_score: conn.min_score,
            bright_on_dark: conn.bright_on_dark,
            min_gradient: conn.min_gradient,
        };
        let mut valves = RouterValves::new(&host.router);
        let outcome = teach_pick_depth(PickDepthTeach {
            router: &host.router,
            axis: &mut axis,
            measurer: &mut measurer,
            tip: &mut tip,
            valves: &mut valves,
            vacuum: None,
            head,
            head_id: HeadId(head_no),
            feeder: slot,
            correction,
            nozzle_id: nozzle_id.map(NozzleId),
            camera_station: Some(camera_station),
            safe_z_steps,
            config: &PickDepthConfig {
                step_increment_steps,
                max_descent_steps,
                descend_sign,
                ..PickDepthConfig::default()
            },
            now_unix_ms: now_unix_ms(),
        })?;
        store.record_pick_depth(outcome.depth.clone(), "teach-depth").map_err(|e| e.to_string())?;
        println!(
            "feeder {} head {}: pick depth {} steps (safe {}), verified {:?} — recorded in {}. A part is on the nozzle: clear it before the next teach or run.",
            outcome.depth.feeder,
            outcome.depth.head,
            outcome.depth.pick_z_steps,
            outcome.depth.safe_z_steps,
            outcome.depth.verified_by,
            store.path().display()
        );
        Ok(())
    }
}

#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
pub use hardware::{teach_depth_cmd, teach_feeder_cmd};
