//! `smt calibrate`: feeder↔nozzle calibration on the machine host.
//!
//! The teach commands move real hardware and need the vendor SDKs
//! (`--features mvs-ffi,zmc-ffi`); `diagnose` and `apply` need only the job
//! file and the store, and run anywhere.
//!
//! The store is one SQLite file (default `./calibration.db`), holding the
//! [`FeederBank`](smt_contract::feeder_bank::FeederBank) — the only
//! calibration state. The JSON store of the previous step is retired; see
//! `smt-calibration`'s crate docs.
//!
//! # What each command does
//!
//! * `diagnose` — one line per (feeder, head) pair the job needs, with its
//!   calibration state. No hardware.
//! * `apply` — plan the job, apply the bank, print the calibrated sequence
//!   (or `REFUSED` per step). No hardware, no motion.
//! * `teach-feeder` — measure one feeder's pick point with the top camera
//!   and record it in the bank. `--sprocket` finds the EIA-481 sprocket hole
//!   instead of the part and derives the pocket from the fixed offsets
//!   (sub-20 µm in one frame); without it the part itself is measured.
//! * `teach-depth` — teach one (feeder, head) pick depth, verified by the
//!   bottom-camera tip check (the vacuum-switch link path is not decoded yet,
//!   so the teach runs camera-only and says so). `--deepest-safe-z-steps` is the
//!   hard ceiling (required, no default); per-head trims come from the
//!   bottom-camera focus deltas when focus data exists in the store.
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
//! * Nozzle fitment is an operator duty: the bank tracks no nozzle, so
//!   confirm the fitted nozzle matches the taught one before a run.

use std::path::Path;

#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
use std::net::Ipv4Addr;
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
use std::path::PathBuf;
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
use std::time::Duration;

use smt_calibration::{apply_calibration, diagnose, BankStore};
use smt_job::job::JobPlan;

use crate::pipeline::{sequence, Strategy};

/// Load and parse a job file.
fn load_job(job_path: &Path) -> Result<JobPlan, String> {
    let bytes = std::fs::read(job_path)
        .map_err(|e| format!("cannot read job {}: {e}", job_path.display()))?;
    JobPlan::parse(&bytes).map_err(|e| format!("cannot parse job {}: {e}", job_path.display()))
}

/// Open (or create) the calibration store (SQLite, SCHEMA_VERSION 2).
fn open_store(store_path: &Path) -> Result<BankStore, String> {
    BankStore::open(store_path)
}

/// Wall-clock time in milliseconds since the Unix epoch, saturating.
/// Ungated: `diagnose`/`apply` need it too, without the vendor features.
/// Public for the binary's `run` gate, which timestamps the bank load.
pub fn now_unix_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

/// Print the calibration diagnosis for a job: one line per (feeder, head).
///
/// # Errors
/// The job file or the store cannot be read.
pub fn diagnose_cmd(job_path: &Path, store_path: &Path) -> Result<(), String> {
    let job = load_job(job_path)?;
    let store = open_store(store_path)?;
    let bank = store.load_bank_for_job(&job, now_unix_ms())?;
    println!("store: {}", store.path.display());
    let diagnosis = diagnose(&job, &bank);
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

/// Apply the bank to a planned sequence and print it, one line per step.
///
/// # Errors
/// The job file or the store cannot be read.
pub fn apply_cmd(job_path: &Path, store_path: &Path, strategy: Strategy) -> Result<(), String> {
    let job = load_job(job_path)?;
    let store = open_store(store_path)?;
    let bank = store.load_bank_for_job(&job, now_unix_ms())?;
    let seq = sequence(&job, strategy);
    let calibrated = apply_calibration(&job, seq, &bank);
    println!("store: {}", store.path.display());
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
    use smt_contract::feeder_bank::PickDepth;
    use smt_contract::pneumatic::HeadId;
    use smt_contract::time::TimePoint;
    use smt_link::topology::{MachineRouter, MachineTopology};
    use smt_link::udp::{
        feeder_advance_sequence, FeederIndex, FeederKind, MachineLink, NozzleIndex,
    };
    use smt_vision::frame::{PixelCamera, Roi};
    use smt_vision::matcher::MatchOutcome;
    use smt_vision::sprocket::{
        detect_sprocket_hole, pocket_candidates_from_sprocket, tape_geometry,
    };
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

    /// The top camera as a sprocket-hole measurer (EIA-481 auto-teach): find
    /// the 1.50 mm sprocket hole instead of the part, derive the pocket
    /// candidates from the fixed offsets, and verify each candidate with the
    /// part detector before returning it.
    ///
    /// The pocket pitch is taken as 2 mm — the superset geometry: for a 4 mm
    /// tape the extra (2.00 mm) candidate is an empty inter-pocket gap and
    /// the verifier rejects it, while for a 2 mm tape both phases are real
    /// pockets and the one nearest the table XY wins. The tape feed direction
    /// is not assumed either: all four axis directions are tried, because
    /// the verifier — a part in the candidate's ROI — decides, not the
    /// assumed geometry. What is returned is always the sprocket-derived
    /// position (sub-20 µm in one frame), never the part centroid.
    struct SprocketMeasurer<'a> {
        camera: &'a mut MvsCamera,
        origin: Instant,
        px_to_mm: f64,
        flip_x: bool,
        flip_y: bool,
        min_score: f64,
        bright_on_dark: bool,
        min_gradient: f64,
    }

    impl PositionMeasurer for SprocketMeasurer<'_> {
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
            let (w, h) = (f64::from(frame.handle.width_px), f64::from(frame.handle.height_px));
            let hole = match detect_sprocket_hole(
                &frame,
                (w / 2.0, h / 2.0),
                self.px_to_mm,
                self.min_gradient,
            ) {
                MatchOutcome::Found(d) => d,
                MatchOutcome::NotFound => {
                    return Err(format!(
                        "feeder {feeder}: no sprocket hole visible in the top-camera frame — check the LED and the tape position"
                    ));
                }
                MatchOutcome::Error(e) => {
                    return Err(format!("feeder {feeder}: sprocket-hole detection failed: {e}"));
                }
            };
            if hole.score < self.min_score {
                return Err(format!(
                    "feeder {feeder}: sprocket hole found but score {:.2} < {:.2} — not trusted",
                    hole.score, self.min_score
                ));
            }
            // Hole centre in machine millimetres at the gantry position.
            let dx_px = hole.position_px.0 - w / 2.0;
            let dy_px = hole.position_px.1 - h / 2.0;
            let hole_x = gantry_x_mm + if self.flip_x { -dx_px } else { dx_px } * self.px_to_mm;
            let hole_y = gantry_y_mm + if self.flip_y { -dy_px } else { dy_px } * self.px_to_mm;
            let Some(tape) = tape_geometry(8.0, 2.0) else {
                return Err("feeder {feeder}: 8 mm / 2 mm tape geometry is unspecified".to_owned());
            };
            // Every candidate from every feed direction; verify each with the
            // part detector in a small ROI, and keep the verified candidate
            // nearest the table XY (the pocket the feeder presents).
            let mut best: Option<(f64, f64)> = None;
            let mut best_dist = f64::MAX;
            for feed in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
                for (cx, cy) in pocket_candidates_from_sprocket(hole_x, hole_y, feed, tape) {
                    if !self.part_at_candidate(&frame, cx, cy, gantry_x_mm, gantry_y_mm) {
                        continue;
                    }
                    let dist = (cx - gantry_x_mm).hypot(cy - gantry_y_mm);
                    if dist < best_dist {
                        best_dist = dist;
                        best = Some((cx, cy));
                    }
                }
            }
            best.ok_or_else(|| {
                format!(
                    "feeder {feeder}: sprocket hole found at ({hole_x:.2}, {hole_y:.2}) but no part at any EIA-481 pocket candidate — the tape geometry does not match this tape, or the pocket is empty"
                )
            })
        }
    }

    impl SprocketMeasurer<'_> {
        /// Whether a part is visible in a small ROI around a pocket candidate.
        /// The ROI is 3 mm square (covers 0201..0805); the check is only
        /// presence above the score threshold, not a position — the returned
        /// position is the sprocket-derived candidate.
        fn part_at_candidate(
            &mut self,
            frame: &smt_vision::frame::GrayFrame,
            cx_mm: f64,
            cy_mm: f64,
            gantry_x_mm: f64,
            gantry_y_mm: f64,
        ) -> bool {
            let (w, h) = (frame.handle.width_px, frame.handle.height_px);
            let half_px = (1.5 / self.px_to_mm).max(1.0);
            let ccx = w as f64 / 2.0
                + if self.flip_x { -(cx_mm - gantry_x_mm) } else { cx_mm - gantry_x_mm }
                    / self.px_to_mm;
            let ccy = h as f64 / 2.0
                + if self.flip_y { -(cy_mm - gantry_y_mm) } else { cy_mm - gantry_y_mm }
                    / self.px_to_mm;
            let x0 = (ccx - half_px).max(0.0) as u32;
            let y0 = (ccy - half_px).max(0.0) as u32;
            let x1 = (ccx + half_px).min(f64::from(w)) as u32;
            let y1 = (ccy + half_px).min(f64::from(h)) as u32;
            if x1 <= x0 || y1 <= y0 {
                return false;
            }
            let roi = Roi { x: x0, y: y0, width: x1 - x0, height: y1 - y0 };
            match align_chip_subpixel(frame, Some(roi), self.bright_on_dark, self.min_gradient) {
                MatchOutcome::Found(d) => d.score >= self.min_score,
                _ => false,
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

    /// Teach one feeder's measured pick point and record it in the bank.
    ///
    /// With `sprocket`, the EIA-481 sprocket hole is measured instead of the
    /// part (upper LED on for the measurement, off afterwards); without it
    /// the part itself is measured.
    ///
    /// # Errors
    /// Any refusal from the teach, or the store write.
    pub fn teach_feeder_cmd(
        conn: &TeachConn,
        feeder_no: u8,
        kind: FeederKind,
        interval: std::time::Duration,
        sprocket: bool,
    ) -> Result<(), String> {
        let mut host = connect(conn)?;
        let job = load_job(&conn.job_path)?;
        let slot = job
            .feeders
            .get(i64::from(feeder_no))
            .ok_or_else(|| format!("feeder {feeder_no} is not in the job's feeder table"))?;
        let mut store = open_store(&conn.store_path)?;
        let mut bank = store.load_bank_for_job(&job, now_unix_ms())?;
        if sprocket {
            // The sprocket hole is a dark hole on bright tape (or the reverse
            // on dark tape); either way it needs the ring light.
            host.router
                .set_camera_led(true, true)
                .map_err(|e| format!("upper LED on failed: {e}"))?;
        }
        let measured = {
            let mut advancer = LinkAdvancer { link: &host.link, kind, interval };
            let result = if sprocket {
                let mut measurer = SprocketMeasurer {
                    camera: &mut host.top,
                    origin: host.origin,
                    px_to_mm: conn.top_px_mm,
                    flip_x: conn.top_flip_x,
                    flip_y: conn.top_flip_y,
                    min_score: conn.min_score,
                    bright_on_dark: conn.bright_on_dark,
                    min_gradient: conn.min_gradient,
                };
                teach_feeder(
                    &host.router,
                    &mut measurer,
                    &mut advancer,
                    slot,
                    &FeederTeachConfig::default(),
                    now_unix_ms(),
                )
            } else {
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
                teach_feeder(
                    &host.router,
                    &mut measurer,
                    &mut advancer,
                    slot,
                    &FeederTeachConfig::default(),
                    now_unix_ms(),
                )
            };
            if sprocket {
                // Restore the LED whatever the teach did; a stuck LED is a
                // warning, never a reason to lose a recorded measurement.
                if let Err(e) = host.router.set_camera_led(true, false) {
                    eprintln!("warning: upper LED off failed: {e}");
                }
            }
            result?
        };
        if !bank.record_measurement(
            feeder_no,
            measured.pick_x_mm,
            measured.pick_y_mm,
            now_unix_ms(),
            "teach-feeder",
        ) {
            return Err(format!("feeder {feeder_no} is not in the bank — load the job first"));
        }
        let state = bank
            .get(feeder_no)
            .ok_or_else(|| format!("feeder {feeder_no} vanished from the bank"))?;
        store.save_slot(state)?;
        store.record_audit(
            feeder_no,
            "teach-feeder",
            &format!(
                "pick point ({:.3}, {:.3}) for {} {}{}",
                measured.pick_x_mm,
                measured.pick_y_mm,
                measured.part,
                measured.package,
                if sprocket { " (sprocket)" } else { "" }
            ),
            now_unix_ms(),
        )?;
        println!(
            "feeder {}: pick point ({:.3}, {:.3}) mm for {} {} — table ({:.2}, {:.2}), delta ({:+.3}, {:+.3}){} — recorded in {}",
            measured.feeder,
            measured.pick_x_mm,
            measured.pick_y_mm,
            measured.part,
            measured.package,
            slot.x_mm,
            slot.y_mm,
            measured.pick_x_mm - slot.x_mm,
            measured.pick_y_mm - slot.y_mm,
            if sprocket { " (sprocket hole)" } else { "" },
            store.path.display()
        );
        Ok(())
    }

    /// Teach one (feeder, head) pick depth and record it in the bank.
    /// Camera-only verification: the vacuum-switch link path is not decoded
    /// yet. The feeder must already have a measured pick point — run
    /// `teach-feeder` first. `--deepest-safe-z-steps` is the hard ceiling
    /// (required, no default); per-head trims come from the bottom-camera
    /// focus deltas when focus data exists in the store, and are confirmed
    /// by a pick test — the gate refuses a trimmed target past the ceiling.
    ///
    /// # Errors
    /// Any refusal from the teach, or the store write.
    #[allow(clippy::too_many_arguments)]
    pub fn teach_depth_cmd(
        conn: &TeachConn,
        feeder_no: u8,
        head_no: u8,
        camera_station: (f64, f64),
        safe_z_steps: i64,
        step_increment_steps: i64,
        max_descent_steps: i64,
        descend_sign: i32,
        deepest_safe_z_steps: i64,
    ) -> Result<(), String> {
        println!("note: no vacuum probe — the switch reading is not on the link yet, so this teach verifies by the bottom-camera tip check only");
        println!("note: nozzle fitment is an operator duty — the bank tracks no nozzle; confirm the fitted nozzle matches the taught one");
        let mut host = connect(conn)?;
        let job = load_job(&conn.job_path)?;
        let slot = job
            .feeders
            .get(i64::from(feeder_no))
            .ok_or_else(|| format!("feeder {feeder_no} is not in the job's feeder table"))?;
        let mut store = open_store(&conn.store_path)?;
        let mut bank = store.load_bank_for_job(&job, now_unix_ms())?;
        // The pick point must already be measured: the depth teach never
        // falls back to the table XY.
        let pick_point = match bank.get(feeder_no) {
            Some(state) => match &state.calibration {
                smt_contract::feeder_bank::FeederCalibration::Measured {
                    pick_x_mm,
                    pick_y_mm,
                    ..
                } => (*pick_x_mm, *pick_y_mm),
                _ => {
                    return Err(format!(
                        "feeder {feeder_no} has no measured pick point — run teach-feeder first"
                    ));
                }
            },
            None => {
                return Err(format!("feeder {feeder_no} is not in the bank — load the job first"));
            }
        };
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
            pick_point,
            camera_station: Some(camera_station),
            safe_z_steps,
            config: &PickDepthConfig {
                step_increment_steps,
                max_descent_steps,
                descend_sign,
                deepest_safe_steps: Some(deepest_safe_z_steps),
                ..PickDepthConfig::default()
            },
            now_unix_ms: now_unix_ms(),
        })?;
        // Per-head trims from the bottom-camera focus deltas (reference head
        // = the head just taught), when focus data exists. The taught depth
        // is the reference head's own baseline, so its trim stays 0.
        let mut depth = outcome.depth;
        let trims = store.focus_trims(head_no)?;
        if let PickDepth::TaughtSteps { per_head_trim_steps, .. } = &mut depth {
            *per_head_trim_steps = trims.clone();
        }
        let (baseline, ceiling) = match &depth {
            PickDepth::TaughtSteps { baseline_steps, deepest_safe_steps, .. } => {
                (*baseline_steps, *deepest_safe_steps)
            }
            PickDepth::NotTaught => (0, 0),
        };
        if !bank.record_depth(feeder_no, depth, now_unix_ms()) {
            return Err(format!(
                "feeder {feeder_no} depth could not be recorded — the pick point was invalidated during the teach; re-run teach-feeder"
            ));
        }
        let state = bank
            .get(feeder_no)
            .ok_or_else(|| format!("feeder {feeder_no} vanished from the bank"))?;
        store.save_slot(state)?;
        store.record_audit(
            feeder_no,
            "teach-depth",
            &format!(
                "head {head_no} depth {baseline} steps, ceiling {ceiling}, verified {:?}{}",
                outcome.verified_by,
                if trims.is_empty() {
                    String::new()
                } else {
                    format!(", {} head trim(s) from focus deltas", trims.len())
                }
            ),
            now_unix_ms(),
        )?;
        println!(
            "feeder {} head {}: pick depth {} steps (safe {}, ceiling {}), verified {:?}{} — recorded in {}. A part is on the nozzle: clear it before the next teach or run.",
            feeder_no,
            head_no,
            baseline,
            safe_z_steps,
            ceiling,
            outcome.verified_by,
            if trims.is_empty() {
                String::new()
            } else {
                format!(", {} head trim(s) from focus deltas (confirm with a pick test)", trims.len())
            },
            store.path.display()
        );
        Ok(())
    }
}

#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
pub use hardware::{teach_depth_cmd, teach_feeder_cmd};
