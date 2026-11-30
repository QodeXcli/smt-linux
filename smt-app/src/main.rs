//! `smt` — the host command line. See the crate docs for what it will and will not do.

use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand, ValueEnum};

use smt_app::config::AppConfig;
use smt_app::gates::{self, GateInputs};
use smt_app::pipeline::{self, Strategy};
use smt_app::report::{ReadinessSummary, RunReport};

#[derive(Parser)]
#[command(
    name = "smt",
    version,
    about = "SMT pick-and-place host: plan, simulate, report readiness"
)]
struct Cli {
    /// Path to the TOML config.
    #[arg(short, long, global = true, default_value = "smt.toml")]
    config: PathBuf,
    /// Emit the report as JSON instead of text.
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Command,
}

#[derive(Clone, Copy, ValueEnum)]
enum StrategyArg {
    /// The program's own order.
    FileOrder,
    /// Group picks per feeder.
    GroupByFeeder,
}

impl From<StrategyArg> for Strategy {
    fn from(s: StrategyArg) -> Self {
        match s {
            StrategyArg::FileOrder => Strategy::FileOrder,
            StrategyArg::GroupByFeeder => Strategy::GroupByFeeder,
        }
    }
}

#[derive(Subcommand)]
enum Command {
    /// Evaluate profile-freeze readiness from the legacy parameter directory.
    Readiness,
    /// Parse and cross-check the board program.
    Job,
    /// Build the motion plan and sample its checkpoints.
    Plan {
        /// Feeder-fetch strategy.
        #[arg(long, value_enum, default_value_t = StrategyArg::GroupByFeeder)]
        strategy: StrategyArg,
    },
    /// Run the whole chain over a loopback link, with no hardware.
    DryRun {
        /// Feeder-fetch strategy.
        #[arg(long, value_enum, default_value_t = StrategyArg::GroupByFeeder)]
        strategy: StrategyArg,
        /// Supervisory cycles to execute.
        #[arg(long, default_value_t = 4)]
        cycles: u64,
    },
    /// Observe the supervisory chain over the LIVE UDP link to the controller — no
    /// motion is commanded. Requires a host on the controller's 192.168.1.x segment.
    UdpRun {
        /// Controller IPv4 address, e.g. 192.168.1.116.
        #[arg(long)]
        ip: std::net::Ipv4Addr,
        /// Supervisory cycles to execute.
        #[arg(long, default_value_t = 4)]
        cycles: u64,
    },
    /// Evaluate every production gate; refuse unless all pass. Never opens a port on
    /// a refusal.
    Run,
    /// Dual-camera MJPEG service replacing `camera_service.py` (port 8082): top +
    /// bottom streams, snapshots, nozzle auto-centering, UDP LED control, plus
    /// the Admin Teach panel at `GET /admin` (`/api/admin/*`). Needs
    /// `--features mvs-ffi,zmc-ffi` and both vendor SDKs on the machine host.
    /// Binds `127.0.0.1:8082` by default; `--bind 0.0.0.0` opens it to the
    /// LAN (the admin API has no authentication, so that must be explicit).
    /// XY limits and the bottom-camera station are operator-supplied: without
    /// `--x-min/--x-max/--y-min/--y-max` all admin XY motion refuses; without
    /// `--bottom-cam-x/--bottom-cam-y` verify-pick and trial-place refuse.
    CameraService {
        /// HTTP port.
        #[arg(long, default_value_t = 8082)]
        port: u16,
        /// HTTP bind address (loopback by default; see the variant docs).
        #[arg(long, default_value = "127.0.0.1")]
        bind: std::net::Ipv4Addr,
        /// Gantry board IPv4 (LED + feeders).
        #[arg(long, default_value = "192.168.1.116")]
        gantry_ip: std::net::Ipv4Addr,
        /// Head board IPv4 (LED + Z/R/valves).
        #[arg(long, default_value = "192.168.2.116")]
        head_ip: std::net::Ipv4Addr,
        /// ZMC303X IPv4 (topology router backend).
        #[arg(long, default_value = "192.168.0.11")]
        zmc_ip: std::net::Ipv4Addr,
        /// SQLite store for the feeder bank + v3 admin tables.
        #[arg(long, default_value = "calibration.db")]
        store: std::path::PathBuf,
        /// Machine XY workspace soft limits, mm — all four or none.
        #[arg(long, allow_hyphen_values = true)]
        x_min: Option<f64>,
        /// Machine XY workspace soft limits, mm — all four or none.
        #[arg(long, allow_hyphen_values = true)]
        x_max: Option<f64>,
        /// Machine XY workspace soft limits, mm — all four or none.
        #[arg(long, allow_hyphen_values = true)]
        y_min: Option<f64>,
        /// Machine XY workspace soft limits, mm — all four or none.
        #[arg(long, allow_hyphen_values = true)]
        y_max: Option<f64>,
        /// Gantry X where a nozzle sits over the BottomComponent camera — both or neither.
        #[arg(long, allow_hyphen_values = true)]
        bottom_cam_x: Option<f64>,
        /// Gantry Y where a nozzle sits over the BottomComponent camera — both or neither.
        #[arg(long, allow_hyphen_values = true)]
        bottom_cam_y: Option<f64>,
    },
    /// Feeder<->nozzle calibration: `diagnose` and `apply` run anywhere; the
    /// teach commands move real hardware and need `--features mvs-ffi,zmc-ffi`
    /// and both vendor SDKs on the machine host.
    Calibrate {
        #[command(subcommand)]
        op: CalibrateOp,
    },
}

#[derive(Subcommand)]
enum CalibrateOp {
    /// Print the calibration state of every (feeder, head) pair the job needs.
    Diagnose {
        #[command(flatten)]
        store: StoreArgs,
    },
    /// Plan the job, apply the store, print the calibrated sequence.
    Apply {
        #[command(flatten)]
        store: StoreArgs,
        /// Feeder-fetch strategy.
        #[arg(long, value_enum, default_value_t = StrategyArg::FileOrder)]
        strategy: StrategyArg,
    },
    /// Teach one feeder's measured pick point with the top camera.
    TeachFeeder {
        #[command(flatten)]
        store: StoreArgs,
        #[command(flatten)]
        conn: TeachConnArgs,
        /// Feeder number to teach.
        #[arg(long)]
        feeder: u8,
        /// Feeder kind: pneumatic or electric (electric refuses honestly).
        #[arg(long, value_enum)]
        kind: FeederKindArg,
        /// Advance interval from the feeder grid's 间隔时间 column, ms.
        /// No default: it is per-feeder data, not a constant.
        #[arg(long)]
        advance_interval_ms: u64,
        /// EIA-481 sprocket auto-teach: find the 1.50 mm sprocket hole
        /// instead of the part and derive the pocket from the fixed offsets.
        #[arg(long)]
        sprocket: bool,
    },
    /// Teach one (feeder, head) pick depth, camera-only verification.
    TeachDepth {
        #[command(flatten)]
        store: StoreArgs,
        #[command(flatten)]
        conn: TeachConnArgs,
        /// Feeder number to teach.
        #[arg(long)]
        feeder: u8,
        /// Head position 1..=12.
        #[arg(long)]
        head: u8,
        /// Gantry XY that puts this head's tip over the bottom camera.
        #[arg(long, allow_hyphen_values = true)]
        camera_station_x: f64,
        /// Gantry XY that puts this head's tip over the bottom camera.
        #[arg(long, allow_hyphen_values = true)]
        camera_station_y: f64,
        /// Safe/travel Z, motor steps (operator-measured).
        #[arg(long, allow_hyphen_values = true)]
        safe_z_steps: i64,
        /// Descent increment per probe step, motor steps.
        #[arg(long, allow_hyphen_values = true, default_value_t = 10)]
        step_increment_steps: i64,
        /// Maximum descent below the safe height, motor steps.
        #[arg(long, allow_hyphen_values = true, default_value_t = 2000)]
        max_descent_steps: i64,
        /// Descent sign: -1 (default; z pulses decrease as nozzles descend,
        /// 2026-09-12 incident) or +1 if a jog test shows the opposite.
        #[arg(long, allow_hyphen_values = true, default_value_t = -1)]
        descend_sign: i32,
        /// Hard ceiling for the taught depth, absolute motor steps
        /// (operator-measured): the deepest step the teach may ever probe.
        /// Descent is negative on this machine, so this MUST be negative
        /// (0 = up/home) — a positive value is refused before any motion
        /// (a forgotten minus, or a focus_z_steps value pasted as a
        /// ceiling). No default: a guessed ceiling is worse than none —
        /// the teach refuses above it, and the gate refuses any target
        /// deeper than it.
        #[arg(long, allow_hyphen_values = true)]
        deepest_safe_z_steps: i64,
    },
}

/// Job file + calibration store, shared by every `calibrate` command.
#[derive(clap::Args)]
struct StoreArgs {
    /// Job file (feeder table).
    #[arg(long)]
    job: PathBuf,
    /// Calibration store file (SQLite).
    #[arg(long, default_value = "calibration.db")]
    store: PathBuf,
}

/// Connection + measurement parameters, shared by the teach commands.
#[derive(clap::Args)]
struct TeachConnArgs {
    /// Gantry board IPv4 (feeders).
    #[arg(long, default_value = "192.168.1.116")]
    gantry_ip: std::net::Ipv4Addr,
    /// Head board IPv4 (Z/R/valves).
    #[arg(long, default_value = "192.168.2.116")]
    head_ip: std::net::Ipv4Addr,
    /// ZMC303X IPv4 (motion).
    #[arg(long, default_value = "192.168.0.11")]
    zmc_ip: std::net::Ipv4Addr,
    /// Millimetres per top-camera pixel (operator-measured or nine-point).
    #[arg(long)]
    top_px_mm: f64,
    /// Minimum subpixel match score to accept a measurement.
    #[arg(long, default_value_t = 0.5)]
    min_score: f64,
    /// Subpixel gradient threshold.
    #[arg(long, default_value_t = 8.0)]
    min_gradient: f64,
    /// Parts are dark on bright tape (default: bright on dark tape).
    #[arg(long)]
    dark_on_bright: bool,
    /// Image +x is mirrored against machine +X.
    #[arg(long)]
    top_flip_x: bool,
    /// Image +y is mirrored against machine +Y.
    #[arg(long)]
    top_flip_y: bool,
    /// Z soft-limit low bound, motor steps (operator-measured).
    #[arg(long, allow_hyphen_values = true)]
    z_min_steps: i64,
    /// Z soft-limit high bound, motor steps (operator-measured).
    #[arg(long, allow_hyphen_values = true)]
    z_max_steps: i64,
    /// Z backlash margin, motor steps.
    #[arg(long, default_value_t = 0)]
    z_backlash_steps: i64,
    /// Z settle tolerance for the telemetry wait, motor steps.
    #[arg(long, default_value_t = 5)]
    z_settle_tol_steps: i64,
    /// Z settle timeout, ms.
    #[arg(long, default_value_t = 5000)]
    z_settle_timeout_ms: u64,
}

#[derive(Clone, Copy, clap::ValueEnum)]
enum FeederKindArg {
    /// `气动飞达` — pneumatic.
    Pneumatic,
    /// `电动飞达` — electric (refuses: sequence unknown).
    Electric,
}

impl From<FeederKindArg> for smt_link::udp::FeederKind {
    fn from(k: FeederKindArg) -> Self {
        match k {
            FeederKindArg::Pneumatic => smt_link::udp::FeederKind::Pneumatic,
            FeederKindArg::Electric => smt_link::udp::FeederKind::Electric,
        }
    }
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    // The camera service is a long-lived server, not a report-producing command:
    // it bypasses the config/report flow entirely.
    if let Command::CameraService {
        port,
        bind,
        gantry_ip,
        head_ip,
        zmc_ip,
        store,
        x_min,
        x_max,
        y_min,
        y_max,
        bottom_cam_x,
        bottom_cam_y,
    } = &cli.command
    {
        return run_camera_service(
            *port,
            *bind,
            *gantry_ip,
            *head_ip,
            *zmc_ip,
            store.clone(),
            (*x_min, *x_max, *y_min, *y_max),
            (*bottom_cam_x, *bottom_cam_y),
        );
    }
    // Calibration likewise bypasses the config/report flow (it has its own
    // job/store inputs); `diagnose` and `apply` need no hardware at all.
    if let Command::Calibrate { op } = &cli.command {
        return run_calibrate(op);
    }
    match execute(&cli) {
        Ok((report, ok)) => {
            let text = if cli.json {
                report.to_json().unwrap_or_else(|e| format!("{{\"error\":\"{e}\"}}"))
            } else {
                report.render_text()
            };
            println!("{text}");
            if ok {
                ExitCode::SUCCESS
            } else {
                ExitCode::from(2)
            }
        }
        Err(e) => {
            eprintln!("smt: {e}");
            ExitCode::from(1)
        }
    }
}

/// Run the dual-camera MJPEG service (both vendor SDKs present).
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
#[allow(clippy::too_many_arguments)]
fn run_camera_service(
    port: u16,
    bind: std::net::Ipv4Addr,
    gantry_ip: std::net::Ipv4Addr,
    head_ip: std::net::Ipv4Addr,
    zmc_ip: std::net::Ipv4Addr,
    store: std::path::PathBuf,
    xy: (Option<f64>, Option<f64>, Option<f64>, Option<f64>),
    bottom_cam: (Option<f64>, Option<f64>),
) -> ExitCode {
    // Validate the operator-supplied geometry before opening any hardware:
    // limits all-or-none with min < max; bottom station both-or-neither and
    // inside the limits when limits are set.
    let xy_limits_mm = match xy {
        (Some(xmin), Some(xmax), Some(ymin), Some(ymax)) => {
            if !(xmin < xmax && ymin < ymax) {
                eprintln!("smt camera-service: --x-min must be < --x-max and --y-min < --y-max");
                return ExitCode::from(2);
            }
            Some(((xmin, xmax), (ymin, ymax)))
        }
        (None, None, None, None) => None,
        _ => {
            eprintln!(
                "smt camera-service: --x-min/--x-max/--y-min/--y-max must be given together (or not at all)"
            );
            return ExitCode::from(2);
        }
    };
    let bottom_cam_center_xy_mm = match bottom_cam {
        (Some(x), Some(y)) => {
            if let Some(((xmin, xmax), (ymin, ymax))) = xy_limits_mm {
                if !(x >= xmin && x <= xmax && y >= ymin && y <= ymax) {
                    eprintln!(
                        "smt camera-service: --bottom-cam-x/--bottom-cam-y must lie inside the XY limits"
                    );
                    return ExitCode::from(2);
                }
            }
            Some((x, y))
        }
        (None, None) => None,
        _ => {
            eprintln!(
                "smt camera-service: --bottom-cam-x and --bottom-cam-y must be given together (or not at all)"
            );
            return ExitCode::from(2);
        }
    };
    let config = smt_app::camera_service::CameraServiceConfig {
        bind,
        port,
        gantry_ip,
        head_ip,
        zmc_ip,
        store,
        xy_limits_mm,
        bottom_cam_center_xy_mm,
    };
    match smt_app::camera_service::run(config) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("smt camera-service: {e}");
            ExitCode::from(1)
        }
    }
}

/// The `camera-service` subcommand without the vendor features: refuse clearly.
#[cfg(not(all(feature = "mvs-ffi", feature = "zmc-ffi")))]
#[allow(clippy::too_many_arguments)]
fn run_camera_service(
    _port: u16,
    _bind: std::net::Ipv4Addr,
    _gantry_ip: std::net::Ipv4Addr,
    _head_ip: std::net::Ipv4Addr,
    _zmc_ip: std::net::Ipv4Addr,
    _store: std::path::PathBuf,
    _xy: (Option<f64>, Option<f64>, Option<f64>, Option<f64>),
    _bottom_cam: (Option<f64>, Option<f64>),
) -> ExitCode {
    eprintln!(
        "smt camera-service: this binary was built without --features mvs-ffi,zmc-ffi. \
         The service needs the MVS SDK (/opt/MVS) and libzmotion on the machine host. \
         Rebuild with: cargo build -p smt-app --features mvs-ffi,zmc-ffi"
    );
    ExitCode::from(1)
}

/// Run a `calibrate` subcommand. `diagnose` and `apply` need no hardware;
/// the teach commands need the vendor features (see below).
fn run_calibrate(op: &CalibrateOp) -> ExitCode {
    let result = match op {
        CalibrateOp::Diagnose { store } => {
            smt_app::calibrate::diagnose_cmd(&store.job, &store.store)
        }
        CalibrateOp::Apply { store, strategy } => {
            smt_app::calibrate::apply_cmd(&store.job, &store.store, (*strategy).into())
        }
        CalibrateOp::TeachFeeder { store, conn, feeder, kind, advance_interval_ms, sprocket } => {
            run_teach_feeder(store, conn, *feeder, (*kind).into(), *advance_interval_ms, *sprocket)
        }
        CalibrateOp::TeachDepth {
            store,
            conn,
            feeder,
            head,
            camera_station_x,
            camera_station_y,
            safe_z_steps,
            step_increment_steps,
            max_descent_steps,
            descend_sign,
            deepest_safe_z_steps,
        } => run_teach_depth(
            store,
            conn,
            *feeder,
            *head,
            (*camera_station_x, *camera_station_y),
            *safe_z_steps,
            *step_increment_steps,
            *max_descent_steps,
            *descend_sign,
            *deepest_safe_z_steps,
        ),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("smt calibrate: {e}");
            ExitCode::from(1)
        }
    }
}

/// Teach one feeder's pick point (both vendor SDKs present).
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
fn run_teach_feeder(
    store: &StoreArgs,
    conn: &TeachConnArgs,
    feeder: u8,
    kind: smt_link::udp::FeederKind,
    advance_interval_ms: u64,
    sprocket: bool,
) -> Result<(), String> {
    let conn = smt_app::calibrate::TeachConn {
        job_path: store.job.clone(),
        store_path: store.store.clone(),
        gantry_ip: conn.gantry_ip,
        head_ip: conn.head_ip,
        zmc_ip: conn.zmc_ip,
        top_px_mm: conn.top_px_mm,
        min_score: conn.min_score,
        min_gradient: conn.min_gradient,
        bright_on_dark: !conn.dark_on_bright,
        top_flip_x: conn.top_flip_x,
        top_flip_y: conn.top_flip_y,
        z_min_steps: conn.z_min_steps,
        z_max_steps: conn.z_max_steps,
        z_backlash_steps: conn.z_backlash_steps,
        z_settle_tol_steps: conn.z_settle_tol_steps,
        z_settle_timeout: std::time::Duration::from_millis(conn.z_settle_timeout_ms),
    };
    smt_app::calibrate::teach_feeder_cmd(
        &conn,
        feeder,
        kind,
        std::time::Duration::from_millis(advance_interval_ms),
        sprocket,
    )
}

/// Teach one pick depth (both vendor SDKs present).
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
#[allow(clippy::too_many_arguments)]
fn run_teach_depth(
    store: &StoreArgs,
    conn: &TeachConnArgs,
    feeder: u8,
    head: u8,
    camera_station: (f64, f64),
    safe_z_steps: i64,
    step_increment_steps: i64,
    max_descent_steps: i64,
    descend_sign: i32,
    deepest_safe_z_steps: i64,
) -> Result<(), String> {
    let conn = smt_app::calibrate::TeachConn {
        job_path: store.job.clone(),
        store_path: store.store.clone(),
        gantry_ip: conn.gantry_ip,
        head_ip: conn.head_ip,
        zmc_ip: conn.zmc_ip,
        top_px_mm: conn.top_px_mm,
        min_score: conn.min_score,
        min_gradient: conn.min_gradient,
        bright_on_dark: !conn.dark_on_bright,
        top_flip_x: conn.top_flip_x,
        top_flip_y: conn.top_flip_y,
        z_min_steps: conn.z_min_steps,
        z_max_steps: conn.z_max_steps,
        z_backlash_steps: conn.z_backlash_steps,
        z_settle_tol_steps: conn.z_settle_tol_steps,
        z_settle_timeout: std::time::Duration::from_millis(conn.z_settle_timeout_ms),
    };
    smt_app::calibrate::teach_depth_cmd(
        &conn,
        feeder,
        head,
        camera_station,
        safe_z_steps,
        step_increment_steps,
        max_descent_steps,
        descend_sign,
        deepest_safe_z_steps,
    )
}

/// The teach commands without the vendor features: refuse clearly.
#[cfg(not(all(feature = "mvs-ffi", feature = "zmc-ffi")))]
fn run_teach_feeder(
    _store: &StoreArgs,
    _conn: &TeachConnArgs,
    _feeder: u8,
    _kind: smt_link::udp::FeederKind,
    _advance_interval_ms: u64,
    _sprocket: bool,
) -> Result<(), String> {
    Err("smt calibrate teach-feeder needs --features mvs-ffi,zmc-ffi and both vendor SDKs on the machine host. Rebuild with: cargo build -p smt-app --features mvs-ffi,zmc-ffi".to_owned())
}

/// The teach commands without the vendor features: refuse clearly.
#[cfg(not(all(feature = "mvs-ffi", feature = "zmc-ffi")))]
#[allow(clippy::too_many_arguments)]
fn run_teach_depth(
    _store: &StoreArgs,
    _conn: &TeachConnArgs,
    _feeder: u8,
    _head: u8,
    _camera_station: (f64, f64),
    _safe_z_steps: i64,
    _step_increment_steps: i64,
    _max_descent_steps: i64,
    _descend_sign: i32,
    _deepest_safe_z_steps: i64,
) -> Result<(), String> {
    Err("smt calibrate teach-depth needs --features mvs-ffi,zmc-ffi and both vendor SDKs on the machine host. Rebuild with: cargo build -p smt-app --features mvs-ffi,zmc-ffi".to_owned())
}

/// Run a subcommand. Returns the report and whether the outcome counts as success for
/// the exit code (a refused `run` is a correct outcome but a non-zero exit).
fn execute(cli: &Cli) -> Result<(RunReport, bool), Box<dyn std::error::Error>> {
    let cfg = AppConfig::load(&cli.config)?;
    let mut report = RunReport { safety_residuals: gates::residual_lines(), ..Default::default() };

    // Cycle-parameter consistency is a fact of the config alone, so it is evaluated for
    // every subcommand rather than only when a plan is built — a gate must never report
    // a failure it did not actually check.
    let cycle = pipeline::cycle_params(&cfg.cycle)?;
    let mut inputs = GateInputs {
        transport_configured: !cfg.serial.port.is_empty(),
        cycle_params_consistent: cycle.problems().is_empty(),
        ..Default::default()
    };

    match &cli.command {
        Command::Readiness => {
            report.command = "readiness".into();
            let r = pipeline::readiness(&cfg)?;
            inputs.profile_blockers = Some(r.blockers.len());
            report.readiness = Some(r);
        }
        Command::Job => {
            report.command = "job".into();
            let job = pipeline::load_job(&cfg.job_file)?;
            report.job = Some(pipeline::summarize_job(&job));
        }
        Command::Plan { strategy } => {
            report.command = "plan".into();
            let job = pipeline::load_job(&cfg.job_file)?;
            report.job = Some(pipeline::summarize_job(&job));
            let planned = pipeline::build_plan(&cfg, &job, (*strategy).into())?;
            inputs.limits_authoritative = planned.limits.is_authoritative();
            inputs.plan_ready = Some(planned.plan.is_production_ready());
            report.plan = Some(planned.summary);
        }
        Command::DryRun { strategy, cycles } => {
            report.command = "dry-run".into();
            let job = pipeline::load_job(&cfg.job_file)?;
            report.job = Some(pipeline::summarize_job(&job));
            let planned = pipeline::build_plan(&cfg, &job, (*strategy).into())?;
            inputs.limits_authoritative = planned.limits.is_authoritative();
            inputs.plan_ready = Some(planned.plan.is_production_ready());
            report.plan = Some(planned.summary);
            report.dry_run = Some(pipeline::dry_run(*cycles));
        }
        Command::UdpRun { ip, cycles } => {
            report.command = "udp-run".into();
            report.dry_run =
                Some(pipeline::udp_run(*ip, *cycles).map_err(pipeline::PipelineError::LinkIo)?);
        }
        Command::Run => {
            report.command = "run".into();
            // Everything a real run needs is evaluated; nothing is driven unless it all
            // passes. Today it cannot all pass, and the report says exactly why.
            let job = pipeline::load_job(&cfg.job_file)?;
            report.job = Some(pipeline::summarize_job(&job));
            let planned = pipeline::build_plan(&cfg, &job, Strategy::GroupByFeeder)?;
            inputs.limits_authoritative = planned.limits.is_authoritative();
            inputs.plan_ready = Some(planned.plan.is_production_ready());
            report.plan = Some(planned.summary);
            // The feeder gate: when a calibration store is configured, load
            // the bank (seeding missing slots from the job in memory only)
            // and refuse to arm on any slot the job needs that does not
            // admit. When no store is configured the gate stays unevaluated
            // (None) and fails; when the store cannot be opened the same —
            // a run must never arm on a calibration state it did not read.
            if let Some(store_path) = &cfg.calibration_store {
                match smt_calibration::BankStore::open(store_path).and_then(|store| {
                    store.load_bank_for_job(&job, smt_app::calibrate::now_unix_ms())
                }) {
                    Ok(bank) => {
                        inputs.feeder_refusals = Some(smt_calibration::gate_job(&job, &bank));
                    }
                    Err(e) => {
                        eprintln!("feeder calibration store {store_path:?} could not be read: {e}");
                    }
                }
            }
            match pipeline::readiness(&cfg) {
                Ok(r) => {
                    inputs.profile_blockers = Some(r.blockers.len());
                    report.readiness = Some(r);
                }
                Err(e) => {
                    // The check ran and could not complete: that is one real blocker,
                    // not "not evaluated".
                    inputs.profile_blockers = Some(1);
                    report.readiness = Some(ReadinessSummary {
                        ready: false,
                        blockers: vec![format!("legacy parameters not loadable: {e}")],
                    });
                }
            }
        }
        Command::CameraService { .. } => {
            // Intercepted in main() before execute() runs; unreachable here.
            unreachable!("camera-service is handled in main()");
        }
        Command::Calibrate { .. } => {
            // Intercepted in main() before execute() runs; unreachable here.
            unreachable!("calibrate is handled in main()");
        }
    }

    report.gates = gates::evaluate(&inputs);
    report.real_run_permitted = report.all_gates_pass();
    // ⚠ A real run is refused here, before any port is opened. There is no hardware
    // E-stop on this machine; the gates are the only thing standing in for one, and a
    // driver for a real transport is deliberately not wired until they can pass.
    let ok = !matches!(cli.command, Command::Run) || report.real_run_permitted;
    Ok((report, ok))
}
