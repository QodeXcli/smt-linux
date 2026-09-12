//! The composition: files → job → plan → checkpoints → supervisor over a loopback link.
//!
//! Each step returns typed data plus a summary for the report. Nothing here talks to a
//! real serial port: the dry run uses [`LoopbackTransport`], so the whole supervisory
//! chain is exercised end to end with no hardware and no risk.
//!
//! ## What a dry run proves, and honestly does not
//!
//! Only the proofs the app can *really* produce are produced: the link proof from real
//! loopback traffic and the timing proof from a measured host cycle. Motion, perception,
//! configuration and evidence are left [`Proof::NotProduced`] because there is no
//! encoder feedback, camera, frozen profile, or evidence archive behind this process
//! yet. A proof not produced is invalid, never valid (Axiom A2), so the runtime contract
//! comes out *Invalid* and the supervisor **refuses to arm**. That refusal is the point
//! of the dry run: it demonstrates the safety chain doing its job, not a machine that is
//! ready.

use std::path::Path;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use smt_contract::degraded::{DegradedPolicy, PolicyFactor};
use smt_contract::evidence::{
    BuildHash, CalibrationHash, ContentHash, HardwareIdentityHash, ProfileHash, ProvenanceIdentity,
};
use smt_contract::fault::{default_policy_table, policy_table_fingerprint};
use smt_contract::machine_state::MachineState;
use smt_contract::physical_parameter::{
    Identifier, ParameterSource, PhysicalParameter, Unit, ValidationState,
};
use smt_contract::profile::{CalibrationArtifact, HardwareIdentity};
use smt_contract::runtime_contract::{
    ConfigurationProof, EvidenceProof, MotionProof, PerceptionProof, Proof, RuntimeContractLimits,
    TimingProof,
};
use smt_contract::time::{DurationNs, WallClock};
use smt_job::fetch::{
    file_order_feeder_changes, FetchStrategy, FileOrder, GroupByFeeder, PickSequence,
};
use smt_job::{JobParseError, JobPlan};
use smt_link::clock::StdClock;
use smt_link::evidence::EvidenceCounters;
use smt_link::link::{LinkConfig, SerialLink};
use smt_link::motion::MotionTracker;
use smt_link::transport::LoopbackTransport;
use smt_link::udp::{is_status_frame, parse_telemetry, UdpHealth, UdpLink};
use smt_migration::freeze_bridge::{readiness as freeze_readiness, ProfileMetadata};
use smt_migration::{load_dir, LoadError};
use smt_planner::checkpoint;
use smt_planner::cycle::CycleParams;
use smt_planner::limits::{AxisLimit, LimitError};
use smt_planner::profile::ProfileKind;
use smt_planner::program::Pose;
use smt_planner::{MotionLimits, Plan, Planner};
use smt_protocol::checksum::ChecksumStrategy;
use smt_protocol::opcode::{CommandId, SubId};
use smt_supervisor::supervisor::{CycleInputs, SafetyInputs, Supervisor, SupervisorConfig};
use smt_supervisor::OperatorCommand;
use std::net::Ipv4Addr;

use crate::config::{AppConfig, CycleConfig, LimitsConfig};
use crate::report::{DryRunSummary, JobSummary, PlanSummary, ReadinessSummary};

/// Which feeder-fetch strategy to plan with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Strategy {
    /// The program's own order.
    FileOrder,
    /// Group picks per feeder to cut gantry revisits.
    GroupByFeeder,
}

impl Strategy {
    /// Stable name for reports.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Strategy::FileOrder => "file-order",
            Strategy::GroupByFeeder => "group-by-feeder",
        }
    }
}

/// Why a pipeline step failed outright (as opposed to producing defects).
#[derive(Debug)]
pub enum PipelineError {
    /// The job file could not be read.
    JobIo(std::io::Error),
    /// The UDP link to the controller could not be opened.
    LinkIo(std::io::Error),
    /// The job file could not be parsed.
    Job(JobParseError),
    /// The legacy parameter directory could not be loaded.
    Load(LoadError),
    /// A configured motion limit was not a positive finite number.
    Limits(LimitError),
    /// The configured profile shape was not recognised.
    UnknownProfile(String),
}

impl std::fmt::Display for PipelineError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PipelineError::JobIo(e) => write!(f, "cannot read job file: {e}"),
            PipelineError::LinkIo(e) => write!(f, "cannot open UDP link: {e}"),
            PipelineError::Job(e) => write!(f, "job file: {e}"),
            PipelineError::Load(e) => write!(f, "legacy parameters: {e:?}"),
            PipelineError::Limits(e) => write!(f, "motion limits: {e}"),
            PipelineError::UnknownProfile(p) => {
                write!(f, "unknown profile {p:?}; use \"scurve\" or \"trapezoidal\"")
            }
        }
    }
}

impl std::error::Error for PipelineError {}

/// Load and cross-check the board program.
///
/// # Errors
/// [`PipelineError`] if the file is unreadable or unparseable. Cross-check defects are
/// *not* errors; they are in the returned plan.
pub fn load_job(path: impl AsRef<Path>) -> Result<JobPlan, PipelineError> {
    let bytes = std::fs::read(path).map_err(PipelineError::JobIo)?;
    JobPlan::parse(&bytes).map_err(PipelineError::Job)
}

/// Summarise a job for the report.
#[must_use]
pub fn summarize_job(job: &JobPlan) -> JobSummary {
    JobSummary {
        tasks: job.tasks.len(),
        enabled: job.enabled_count(),
        feeder_slots: job.feeders.slots().len(),
        feeders_loaded: job.feeders.loaded_count(),
        panel_copies: job.panels.len(),
        total_placements: job.total_placements(),
        defects: job.defects.iter().map(ToString::to_string).collect(),
        redactions: job.other.redactions(),
    }
}

/// Turn the config's cycle section into planner parameters.
///
/// # Errors
/// [`PipelineError::UnknownProfile`] for an unrecognised profile name.
pub fn cycle_params(cfg: &CycleConfig) -> Result<CycleParams, PipelineError> {
    let profile = match cfg.profile.to_ascii_lowercase().as_str() {
        "scurve" | "s-curve" => ProfileKind::SCurve,
        "trapezoidal" | "trapezoid" => ProfileKind::Trapezoidal,
        other => return Err(PipelineError::UnknownProfile(other.to_owned())),
    };
    Ok(CycleParams {
        safe_z_mm: cfg.safe_z_mm,
        pick_z_mm: cfg.pick_z_mm,
        place_z_mm: cfg.place_z_mm,
        settle: DurationNs::from_millis(cfg.settle_ms),
        purge: DurationNs::from_millis(cfg.purge_ms),
        profile,
    })
}

/// Motion limits from config: the operator's validated numbers if given, otherwise the
/// planner's explicitly non-authoritative placeholder.
///
/// # Errors
/// [`PipelineError::Limits`] if a configured ceiling is not a positive finite number.
pub fn motion_limits(cfg: Option<&LimitsConfig>) -> Result<MotionLimits, PipelineError> {
    let Some(l) = cfg else {
        return Ok(MotionLimits::conservative_placeholder());
    };
    let ax = |v: [f64; 3]| AxisLimit::new(v[0], v[1], v[2]).map_err(PipelineError::Limits);
    Ok(MotionLimits::validated(ax(l.x)?, ax(l.y)?, ax(l.z)?, ax(l.r)?))
}

/// The pick sequence for a strategy.
#[must_use]
pub fn sequence(job: &JobPlan, strategy: Strategy) -> PickSequence {
    match strategy {
        Strategy::FileOrder => FileOrder.plan(job),
        Strategy::GroupByFeeder => GroupByFeeder.plan(job),
    }
}

/// A built plan plus everything the report needs about it.
#[derive(Debug)]
pub struct Planned {
    /// The plan.
    pub plan: Plan,
    /// The limits it was built with.
    pub limits: MotionLimits,
    /// The cycle parameters it was built with.
    pub cycle: CycleParams,
    /// Its summary.
    pub summary: PlanSummary,
}

/// Build the motion plan and sample its checkpoints.
///
/// # Errors
/// [`PipelineError`] for a bad limit or profile name in the config.
pub fn build_plan(
    cfg: &AppConfig,
    job: &JobPlan,
    strategy: Strategy,
) -> Result<Planned, PipelineError> {
    let limits = motion_limits(cfg.limits.as_ref())?;
    let cycle = cycle_params(&cfg.cycle)?;
    let seq = sequence(job, strategy);
    let start = Pose::new(0.0, 0.0, cfg.cycle.safe_z_mm, 0.0);
    let plan = Planner::new(limits, cycle).plan(job, &seq, start);
    let checkpoints = checkpoint::sample(&plan.program, plan.start_pose, cfg.checkpoint_dt_s);
    let summary = PlanSummary {
        strategy: strategy.name().to_owned(),
        placed: plan.placed,
        duration_s: plan.program.duration(),
        ops: plan.program.ops.len(),
        safety_relevant_ops: plan.program.safety_relevant_count(),
        checkpoints: checkpoints.len(),
        feeder_changes: seq.feeder_changes,
        feeder_changes_file_order: file_order_feeder_changes(job),
        production_ready: plan.is_production_ready(),
        defects: plan.defects.iter().map(|d| format!("{d:?}")).collect(),
    };
    Ok(Planned { plan, limits, cycle, summary })
}

/// Wall-clock "now" for the archive.
fn now() -> WallClock {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0);
    WallClock::from_unix_millis(ms)
}

/// Profile metadata for a readiness check.
///
/// These are the values the *build system and calibration runs* would supply. None are
/// real yet, and it does not matter for readiness: the migrated data alone carries
/// enough blockers that the outcome is NOT READY regardless. The placeholder identity
/// is visibly synthetic so it can never be mistaken for a frozen profile.
fn provisional_metadata(validated: Vec<smt_contract::profile::AxisLimits>) -> ProfileMetadata {
    let policies = default_policy_table();
    let now = now();
    let sigma = PhysicalParameter::new(
        0.01,
        Unit::Millimeter,
        0.0,
        1.0,
        0.001,
        ParameterSource::MeasuredCalibration,
        ValidationState::Validated { by: "unset".into(), at_unix_millis: 0 },
    )
    .expect("constant parameter is valid");
    ProfileMetadata {
        identity: ProvenanceIdentity {
            build: BuildHash(ContentHash([0u8; 32])),
            profile: ProfileHash(ContentHash([0u8; 32])),
            hardware: HardwareIdentityHash(ContentHash([0u8; 32])),
            calibration: CalibrationHash(ContentHash([0u8; 32])),
            policy_fingerprint: policy_table_fingerprint(&policies),
        },
        hardware: HardwareIdentity {
            board_serial: Identifier("UNSET".into()),
            firmware_build: Identifier("UNSET".into()),
            protocol_version: Identifier("UNSET".into()),
            drive_model: Identifier("Haijie 60E7L-M01330 (reported)".into()),
            qualified_baud_rate: 115_200,
        },
        runtime_limits: RuntimeContractLimits::provisional(),
        degraded_policy: DegradedPolicy {
            velocity_factor: PolicyFactor::new(0.3).expect("valid factor"),
            acceleration_factor: PolicyFactor::new(0.3).expect("valid factor"),
            placement_permitted: false,
        },
        calibration: vec![CalibrationArtifact {
            name: Identifier("camera.top".into()),
            hash: CalibrationHash(ContentHash([0u8; 32])),
            valid_from: WallClock::from_unix_millis(now.unix_millis - 86_400_000),
            valid_until: WallClock::from_unix_millis(now.unix_millis + 86_400_000),
            residual_sigma: sigma,
        }],
        now,
        validated_axis_limits: validated,
    }
}

/// Load the legacy parameter directory and evaluate profile-freeze readiness.
///
/// # Errors
/// [`PipelineError::Load`] if the directory cannot be loaded.
pub fn readiness(cfg: &AppConfig) -> Result<ReadinessSummary, PipelineError> {
    let files = load_dir(&cfg.params_dir).map_err(PipelineError::Load)?;
    let r = freeze_readiness(&files, &provisional_metadata(Vec::new()));
    Ok(ReadinessSummary {
        ready: r.is_ready(),
        blockers: r.blockers.iter().map(|b| format!("{b:?}")).collect(),
    })
}

/// A loopback link: the real engine, a transport that echoes.
type Loopback = SerialLink<LoopbackTransport, StdClock>;

/// Run the supervisory chain over a loopback link, with no hardware.
///
/// Walks bring-up to `SafeIdle`, exchanges real (echoed) frames so the link proof is
/// measured, then issues: acknowledge residuals → arm → stop. Arm is expected to be
/// **refused** — see the module docs — and the log shows exactly why.
#[must_use]
pub fn dry_run(cycles: u64) -> DryRunSummary {
    // The framed link speaks the new firmware's protocol, whose checksum is a decision:
    // the same constant the firmware is built with.
    let checksum = ChecksumStrategy::NEW_PROTOCOL;
    let mut link: Loopback = SerialLink::new(
        LoopbackTransport::new(),
        StdClock::new(),
        LinkConfig::provisional(checksum),
    );
    let mut sup = Supervisor::new(SupervisorConfig {
        limits: RuntimeContractLimits::provisional(),
        policies: default_policy_table(),
    });

    let mut log = Vec::new();

    // Bring-up: walk the startup chain in the contract's declared order.
    for state in MachineState::ALL.iter().copied() {
        if state == MachineState::Armed {
            break;
        }
        if sup.advance_startup(state) {
            log.push(format!("startup -> {state:?}"));
        }
    }

    let commands = [
        OperatorCommand::AcknowledgeResiduals {
            operator_id: "dry-run".into(),
            // The ACTIVE set from the contract's snapshot — five today, not the
            // four-entry AS_BUILT constant. See `gates::active_residuals`.
            residuals: crate::gates::active_residuals(),
        },
        OperatorCommand::Arm,
        OperatorCommand::Stop,
    ];

    let mut last_cycle = DurationNs(0);
    let mut worst = DurationNs(0);
    let mut stop_issued = false;
    let mut final_state = sup.machine_state();
    let mut executed = 0;

    for i in 0..cycles {
        let started = Instant::now();

        // Real bytes through the real codec, echoed back: the link proof is measured.
        let _ = link.send(CommandId::GET_STATUS, SubId(0), &[], true);
        let _ = link.poll();

        let command = commands.get(i as usize).cloned().unwrap_or(OperatorCommand::None);
        let inputs = CycleInputs {
            link: Proof::Present(link.proof()),
            motion: Proof::<MotionProof>::NotProduced,
            perception: Proof::<PerceptionProof>::NotProduced,
            configuration: Proof::<ConfigurationProof>::NotProduced,
            timing: Proof::Present(TimingProof {
                last_cycle_duration: last_cycle,
                overruns_in_window: 0,
                worst_cycle_in_window: worst,
            }),
            evidence: Proof::<EvidenceProof>::NotProduced,
            safety: SafetyInputs::as_built(),
            reported_faults: Vec::new(),
            wall_clock: now(),
            command: command.clone(),
        };
        let out = sup.cycle(inputs);
        executed += 1;
        stop_issued |= out.stop_issued;
        final_state = out.machine_state;
        log.push(format!(
            "cycle {}: {:?} -> {:?}; contract {:?}; state {:?}",
            out.cycle.0,
            command_name(&command),
            out.command,
            out.contract,
            out.machine_state
        ));

        let took = DurationNs(u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX));
        last_cycle = took;
        if took.0 > worst.0 {
            worst = took;
        }
    }

    DryRunSummary {
        cycles: executed,
        final_state: format!("{final_state:?}"),
        stop_issued,
        link: format!("{:?}", link.proof()),
        command_log: log,
        link_kind: "loopback link, no hardware".to_owned(),
    }
}

/// Run the supervisory chain over the **live UDP link** to the controller, commanding
/// no motion. Mirrors [`dry_run`], but the link proof is measured from real datagrams
/// via [`UdpHealth`] instead of a serial loopback. Arm is still expected to be refused
/// unless every proof is healthy — the same safety demonstration, now over the real
/// transport the machine actually speaks (`docs/udp-protocol.md`).
///
/// # Errors
/// Fails if the host status port (`:6666`) cannot be bound.
///
/// ⚠ This sends no motion, but a real controller is on the other end. Run it only from
/// a host on the controller's `192.168.1.x` segment.
pub fn udp_run(controller_ip: Ipv4Addr, cycles: u64) -> std::io::Result<DryRunSummary> {
    let link = UdpLink::connect(controller_ip)?;
    let mut health = UdpHealth::new();
    let mut sup = Supervisor::new(SupervisorConfig {
        limits: RuntimeContractLimits::provisional(),
        policies: default_policy_table(),
    });

    let mut log = Vec::new();
    for state in MachineState::ALL.iter().copied() {
        if state == MachineState::Armed {
            break;
        }
        if sup.advance_startup(state) {
            log.push(format!("startup -> {state:?}"));
        }
    }

    let commands = [
        OperatorCommand::AcknowledgeResiduals {
            operator_id: "udp-run".into(),
            residuals: crate::gates::active_residuals(),
        },
        OperatorCommand::Arm,
        OperatorCommand::Stop,
    ];

    let mut buf = [0u8; 128];
    let mut last_cycle = DurationNs(0);
    let mut worst = DurationNs(0);
    let mut stop_issued = false;
    let mut final_state = sup.machine_state();
    let mut executed = 0;
    // Real proofs from the live link: motion from telemetry (open-loop — no encoder),
    // and a fresh evidence archive. Configuration/perception stay NotProduced honestly
    // (no frozen profile yet, no camera), so the supervisor still refuses to arm.
    let mut motion = MotionTracker::default();
    let evidence = EvidenceCounters::new();

    for i in 0..cycles {
        let started = Instant::now();

        // Listen for one telemetry datagram (if any) so the link proof stays measured.
        // No command is sent — this observes the link, it does not drive the machine.
        if let Ok(n) = link.recv(&mut buf) {
            let msg = buf.get(..n).unwrap_or(&[]);
            health.note_datagram(is_status_frame(msg), Instant::now());
            if let Some(t) = parse_telemetry(msg) {
                motion.note_telemetry(t);
            }
        }

        let command = commands.get(i as usize).cloned().unwrap_or(OperatorCommand::None);
        let inputs = CycleInputs {
            link: Proof::Present(health.proof(Instant::now())),
            motion: Proof::Present(motion.proof()),
            perception: Proof::<PerceptionProof>::NotProduced,
            configuration: Proof::<ConfigurationProof>::NotProduced,
            timing: Proof::Present(TimingProof {
                last_cycle_duration: last_cycle,
                overruns_in_window: 0,
                worst_cycle_in_window: worst,
            }),
            evidence: Proof::Present(evidence.proof()),
            safety: SafetyInputs::as_built(),
            reported_faults: Vec::new(),
            wall_clock: now(),
            command: command.clone(),
        };
        let out = sup.cycle(inputs);
        executed += 1;
        stop_issued |= out.stop_issued;
        final_state = out.machine_state;
        log.push(format!(
            "cycle {}: {:?} -> {:?}; contract {:?}; state {:?}",
            out.cycle.0,
            command_name(&command),
            out.command,
            out.contract,
            out.machine_state
        ));

        let took = DurationNs(u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX));
        last_cycle = took;
        if took.0 > worst.0 {
            worst = took;
        }
    }

    Ok(DryRunSummary {
        cycles: executed,
        final_state: format!("{final_state:?}"),
        stop_issued,
        link: format!("{:?}", health.proof(Instant::now())),
        link_kind: format!(
            "LIVE UDP link to {controller_ip} — real controller, no motion commanded"
        ),
        command_log: log,
    })
}

fn command_name(c: &OperatorCommand) -> &'static str {
    match c {
        OperatorCommand::None => "none",
        OperatorCommand::AcknowledgeResiduals { .. } => "acknowledge-residuals",
        OperatorCommand::Arm => "arm",
        OperatorCommand::StartProduction => "start-production",
        OperatorCommand::PauseToArmed => "pause",
        OperatorCommand::Stop => "stop",
        OperatorCommand::ConfirmReHomed => "confirm-rehomed",
        OperatorCommand::RequestReset(_) => "request-reset",
        OperatorCommand::ReturnToSafeIdle => "return-to-safe-idle",
    }
}
