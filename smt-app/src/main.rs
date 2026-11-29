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
    /// bottom streams, snapshots, nozzle auto-centering, UDP LED control. Needs
    /// `--features mvs-ffi,zmc-ffi` and both vendor SDKs on the machine host.
    CameraService {
        /// HTTP port.
        #[arg(long, default_value_t = 8082)]
        port: u16,
        /// Gantry board IPv4 (LED + feeders).
        #[arg(long, default_value = "192.168.1.116")]
        gantry_ip: std::net::Ipv4Addr,
        /// Head board IPv4 (LED + Z/R/valves).
        #[arg(long, default_value = "192.168.2.116")]
        head_ip: std::net::Ipv4Addr,
        /// ZMC303X IPv4 (topology router backend).
        #[arg(long, default_value = "192.168.0.11")]
        zmc_ip: std::net::Ipv4Addr,
    },
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    // The camera service is a long-lived server, not a report-producing command:
    // it bypasses the config/report flow entirely.
    if let Command::CameraService { port, gantry_ip, head_ip, zmc_ip } = &cli.command {
        return run_camera_service(*port, *gantry_ip, *head_ip, *zmc_ip);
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
fn run_camera_service(
    port: u16,
    gantry_ip: std::net::Ipv4Addr,
    head_ip: std::net::Ipv4Addr,
    zmc_ip: std::net::Ipv4Addr,
) -> ExitCode {
    let config = smt_app::camera_service::CameraServiceConfig { port, gantry_ip, head_ip, zmc_ip };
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
fn run_camera_service(
    _port: u16,
    _gantry_ip: std::net::Ipv4Addr,
    _head_ip: std::net::Ipv4Addr,
    _zmc_ip: std::net::Ipv4Addr,
) -> ExitCode {
    eprintln!(
        "smt camera-service: this binary was built without --features mvs-ffi,zmc-ffi. \
         The service needs the MVS SDK (/opt/MVS) and libzmotion on the machine host. \
         Rebuild with: cargo build -p smt-app --features mvs-ffi,zmc-ffi"
    );
    ExitCode::from(1)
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
    }

    report.gates = gates::evaluate(&inputs);
    report.real_run_permitted = report.all_gates_pass();
    // ⚠ A real run is refused here, before any port is opened. There is no hardware
    // E-stop on this machine; the gates are the only thing standing in for one, and a
    // driver for a real transport is deliberately not wired until they can pass.
    let ok = !matches!(cli.command, Command::Run) || report.real_run_permitted;
    Ok((report, ok))
}
