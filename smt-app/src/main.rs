//! `smt` — the host command line. See the crate docs for what it will and will not do.

use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand, ValueEnum};

use smt_app::config::AppConfig;
use smt_app::gates::{self, GateInputs};
use smt_app::mvs_probe;
use smt_app::pipeline::{self, Strategy};
use smt_app::report::{ReadinessSummary, RunReport};
use smt_app::zmc_probe;
use smt_app::zmc_run;
use smt_link::zmc::zbasic::DatumMode;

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
    /// Execute the plan's X/Y path against a SIMULATED `ZMC304X-1`: nothing moves, and
    /// the product is the ZBasic command transcript, the commanded cycle time, the
    /// throughput it implies, and every precondition a live run is still missing.
    /// Open the operator console in a browser on this machine: the two camera panes, the
    /// controls grouped by subsystem with an explanation beside each, and the
    /// pick-and-place program. ⚠ Binds to loopback — it is not put on the factory network.
    Console {
        /// The port to listen on.
        #[arg(long, default_value_t = 8740)]
        port: u16,
    },
    /// Read the ZMC over the real vendor library and command nothing. This is the
    /// command that diffs this project's ZBasic strings against ZDevelop's terminal.
    /// ⚠ Needs a 64-bit Windows host with zmotion.dll beside the binary.
    ZmcProbe {
        /// The controller's address.
        #[arg(long, default_value = smt_zmc_ffi::DEFAULT_ZMC_ADDRESS)]
        address: String,
        /// Reply timeout per command, ms.
        #[arg(long, default_value_t = 2000)]
        timeout_ms: u64,
    },
    /// List the Hikvision cameras this host can see and open none of them. This is the
    /// command that produces the two serial numbers for `smt.toml`.
    /// ⚠ Needs a 64-bit Windows host with the MVS runtime installed.
    MvsProbe,
    ZmcDryRun {
        /// Feeder-fetch strategy.
        #[arg(long, value_enum, default_value_t = StrategyArg::GroupByFeeder)]
        strategy: StrategyArg,
        /// Gantry feed, mm/s.
        #[arg(long, default_value_t = 400.0)]
        speed_mm_s: f64,
        /// Gantry acceleration and deceleration, mm/s².
        #[arg(long, default_value_t = 4_000.0)]
        accel_mm_s2: f64,
        /// The `DATUM` mode to home with (Zmotion recommends 5 or 6, the switch-then-index
        /// pair; 1 and 2 are index-only). Omitted means homing is not configured, which is
        /// the machine's state today and is reported rather than guessed.
        #[arg(long)]
        datum_mode: Option<u8>,
        /// Homing crawl speed, mm/s — the speed the axis lands on its zero point at.
        #[arg(long, default_value_t = 5.0)]
        creep_mm_s: f64,
    },
    /// Evaluate every production gate; refuse unless all pass. Never opens a port on
    /// a refusal.
    Run,
}

fn main() -> ExitCode {
    let cli = Cli::parse();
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
        Command::Console { port } => {
            report.command = "console".into();
            let config = smt_ui::ServerConfig::loopback(*port);
            // Printed, not logged: the operator needs the address to open, and this is
            // the one subcommand that does not return until it is stopped.
            println!("کنسول روی http://127.0.0.1:{port} باز است. برای بستن: Ctrl+C");
            println!("⚠ فقط از همین کامپیوتر در دسترس است؛ روی شبکه کارخانه قرار نمی‌گیرد.");
            smt_ui::serve(config, smt_app::console::MachineConsole::new(cfg.clone()))
                .map_err(pipeline::PipelineError::LinkIo)?;
            // Reached only when the listener ends, which it does not in normal use.
            return Ok((report, true));
        }
        Command::ZmcProbe { address, timeout_ms } => {
            report.command = "zmc-probe".into();
            // The probe sends only queries, so there is no arm gate to pass and no
            // LivePermit to hold — and equally no claim that the machine is still. See
            // smt_app::zmc_probe.
            let timeout = std::time::Duration::from_millis(*timeout_ms);
            let settle = smt_zmc_ffi::ZmcLiveConsole::DEFAULT_SETTLE;
            report.zmc_probe =
                Some(match smt_zmc_ffi::ZmcLiveConsole::open(address, timeout, settle) {
                    Ok(mut console) => zmc_probe::probe(address, &mut console),
                    Err(e) => zmc_probe::not_linked(address, e.to_string()),
                });
        }
        Command::MvsProbe => {
            report.command = "mvs-probe".into();
            // Read-only: `MV_CC_GetSDKVersion` and `MV_CC_EnumDevices`, nothing else. No
            // handle is created, no device opened, no frame taken — so it cannot take a
            // camera away from MVS or the vendor software, and it changes nothing.
            report.mvs_probe = Some(mvs_probe::probe(&cfg.cameras.binding()));
        }
        Command::ZmcDryRun { strategy, speed_mm_s, accel_mm_s2, datum_mode, creep_mm_s } => {
            report.command = "zmc-dry-run".into();
            let job = pipeline::load_job(&cfg.job_file)?;
            report.job = Some(pipeline::summarize_job(&job));
            let planned = pipeline::build_plan(&cfg, &job, (*strategy).into())?;
            inputs.limits_authoritative = planned.limits.is_authoritative();
            inputs.plan_ready = Some(planned.plan.is_production_ready());
            let placed = planned.plan.placed as u64;
            report.plan = Some(planned.summary.clone());
            let profile = smt_link::zmc::gantry::MoveProfile {
                speed_mm_s: *speed_mm_s,
                accel_mm_s2: *accel_mm_s2,
                decel_mm_s2: *accel_mm_s2,
            };
            let mut gantry_cfg = zmc_run::as_built_config(profile);
            gantry_cfg.homing = datum_mode.map(|m| smt_link::zmc::gantry::HomingConfig {
                // The named modes are matched; anything else is carried as the number the
                // commissioning engineer chose rather than mapped onto a nearby meaning.
                mode: match m {
                    1 => DatumMode::IndexOnlyForward,
                    2 => DatumMode::IndexOnlyReverse,
                    5 => DatumMode::SwitchThenIndexForward,
                    6 => DatumMode::SwitchThenIndexReverse,
                    other => DatumMode::Other(other),
                },
                creep_mm_s: *creep_mm_s,
            });
            report.zmc_dry_run =
                Some(zmc_run::zmc_dry_run(&planned.plan.program, placed, gantry_cfg));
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
    }

    report.gates = gates::evaluate(&inputs);
    report.real_run_permitted = report.all_gates_pass();
    // ⚠ A real run is refused here, before any port is opened. There is no hardware
    // E-stop on this machine; the gates are the only thing standing in for one, and a
    // driver for a real transport is deliberately not wired until they can pass.
    let ok = !matches!(cli.command, Command::Run) || report.real_run_permitted;
    Ok((report, ok))
}
