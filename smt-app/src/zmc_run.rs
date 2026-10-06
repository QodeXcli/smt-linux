//! `smt zmc-dry-run`: the whole gantry path, on no hardware.
//!
//! It takes the real job file, builds the real plan, and executes every X/Y move of that
//! plan against `smt_link::zmc::SimulatedZmc` through the same `Gantry` a live run would
//! use. What comes out is the four things a commissioning engineer actually needs before
//! a cable is plugged in:
//!
//! 1. **The command transcript** — every ZBasic string, in order, reviewable against
//!    `ZDevelop`'s own terminal. The argument forms are inferred (the ZBasic software
//!    manual is not held), so this is the artefact that turns an inference into a check.
//! 2. **Whether a live run would be permitted**, and if not, which of the five
//!    preconditions is missing, named.
//! 3. **The commanded cycle time**, trapezoidally costed from the configured dynamics.
//! 4. **The throughput that time implies**, labelled as a prediction and never as a rate.
//!
//! ⚠ It moves nothing and it proves nothing about the wire. `DPOS` advancing in a
//! simulator is two steps removed from a pulse edge leaving a connector.

use serde::{Deserialize, Serialize};

use smt_link::zmc::gantry::{
    AxisMap, Envelope, GantryConfig, LimitInputs, LivePermit, MoveProfile, RackingWatch,
    ZMC_LOW_SPEED_PORT_PPS,
};
use smt_link::zmc::{Gantry, PulseScale, SimulatedZmc};
use smt_planner::program::{Action, MotionProgram};
use smt_supervisor::throughput::Throughput;

/// What a `zmc-dry-run` produced.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ZmcDryRunSummary {
    /// X/Y moves the plan asked for.
    pub moves_requested: usize,
    /// X/Y moves the gantry accepted.
    pub moves_accepted: u64,
    /// Command strings sent, in total.
    pub commands: usize,
    /// How many of those could command motion.
    pub motive_commands: usize,
    /// Moves a soft limit refused — a host-side envelope refusal never reaches here,
    /// so a non-zero count means the envelope and the written limits disagree.
    pub limit_refusals: usize,
    /// Commanded motion time, seconds, trapezoidally costed.
    pub commanded_motion_s: f64,
    /// The throughput that time implies, rendered with its basis.
    pub predicted_throughput: String,
    /// `pulses/mm` in use, and where the figure came from.
    pub scale: String,
    /// Whether a live run would be permitted right now.
    pub live_permitted: bool,
    /// Each unmet precondition for live motion, in a stable order.
    pub live_refusals: Vec<String>,
    /// Whether racking can be watched at all.
    pub racking: String,
    /// What each gantry axis's `ATYPE` decodes to.
    pub axis_types: Vec<String>,
    /// Whether the controller enforces a switch travel limit.
    pub limit_inputs: String,
    /// The first commands of the transcript, for the text report. The whole transcript is
    /// in `transcript` when JSON is asked for.
    pub transcript_head: Vec<String>,
    /// The full command transcript.
    pub transcript: Vec<String>,
    /// Anything the run could not do, rendered.
    pub errors: Vec<String>,
}

/// The gantry configuration this machine would start from today.
///
/// ⚠ Every field that is not measured is marked as not measured, which is why running
/// this is useful and arming it is not: [`PulseScale::migrated_legacy`],
/// [`AxisMap::assumed`], no `Y` gears read, [`RackingWatch::NotFitted`], and no `DATUM`
/// mode chosen. The envelope is the legacy soft limits from
/// `smt_contract::physical_parameter::AxisId` — X to −660 mm, Y to −430 mm.
#[must_use]
pub fn as_built_config(profile: MoveProfile) -> GantryConfig {
    GantryConfig {
        axes: AxisMap::assumed(),
        scale: PulseScale::migrated_legacy(),
        x: Envelope { min_mm: -660.0, max_mm: 0.0 },
        y: Envelope { min_mm: -430.0, max_mm: 0.0 },
        profile,
        pulse_ceiling_pps: ZMC_LOW_SPEED_PORT_PPS,
        y1_gear: None,
        y2_gear: None,
        racking: RackingWatch::NotFitted,
        limit_inputs: LimitInputs::NotWired,
        homing: None,
        initial_stop_mm: None,
    }
}

/// How many transcript lines the text report prints before it stops.
const TRANSCRIPT_HEAD: usize = 24;

/// Run every X/Y move of `program` against a simulated `ZMC`.
///
/// `placements` is what the plan places, used only for the predicted throughput.
#[must_use]
pub fn zmc_dry_run(
    program: &MotionProgram,
    placements: u64,
    config: GantryConfig,
) -> ZmcDryRunSummary {
    let mut errors = Vec::new();

    // Evaluate the live permit before anything else: a report that printed a transcript
    // and left the reader to wonder whether it could be run is the wrong way round.
    let live_refusals = match LivePermit::issue(&config, "", &[]) {
        Ok(_) => Vec::new(),
        Err(rs) => rs.into_iter().map(|r| r.describe().to_owned()).collect(),
    };
    let scale = format!(
        "{} pulses/mm — {}",
        config.scale.pulses_per_mm(),
        config
            .scale
            .source()
            .why_not_authoritative()
            .unwrap_or("measured on this machine against a rule")
    );
    let racking = match config.racking {
        RackingWatch::NotFitted => {
            "NOT FITTED — no encoder reaches the controller, so Y1 cannot be compared \
             against Y2; racking is undetected, not absent"
                .to_owned()
        }
        RackingWatch::Fitted { tolerance_mm } => {
            format!("watched, tolerance {tolerance_mm} mm")
        }
    };

    let limit_inputs = match config.limit_inputs {
        LimitInputs::NotWired => "NOT WIRED — the controller enforces no switch limit, and \
                                  the drive's own P2-15/16/17 are 0, so no hardware travel \
                                  limit exists at either end of the chain"
            .to_owned(),
        LimitInputs::Wired { fwd_in, rev_in, datum_in } => format!(
            "FWD_IN {fwd_in}, REV_IN {rev_in}, datum {}",
            datum_in.map_or_else(|| "not fitted".to_owned(), |d| d.to_string())
        ),
    };

    let mut gantry = Gantry::dry_run(SimulatedZmc::new(), config);
    let axis_types = match gantry.axis_types() {
        Ok(ts) => {
            ts.iter().map(|(axis, t)| format!("axis {axis}: {}", t.describe())).collect::<Vec<_>>()
        }
        Err(e) => {
            errors.push(format!("read ATYPE: {e}"));
            Vec::new()
        }
    };
    if let Err(e) = gantry.configure() {
        errors.push(format!("configure: {e}"));
    }

    // Homing is not configured on this machine (no DATUM mode is chosen), and a dry run
    // must not pretend it is. The simulated gantry is declared homed at the origin so the
    // plan's moves can be costed; the report carries the homing gap as an error line
    // rather than hiding it.
    match gantry.home() {
        Ok(()) => {}
        Err(e) => {
            errors.push(format!(
                "home: {e} — the vendor firmware supplied homing speeds and the initial \
                 stop position on its ok handshake (docs/udp-protocol.md §10.37); that \
                 board no longer moves the gantry, so this is now ours to configure. The \
                 dry run continues from an assumed origin, which a live run cannot do."
            ));
            if let Err(e) = gantry.assume_homed_for_dry_run() {
                errors.push(format!("assume origin: {e}"));
            }
        }
    }

    let targets: Vec<(f64, f64)> = program
        .ops
        .iter()
        .filter_map(|op| match &op.action {
            Action::Move(m) => {
                let to = m.to();
                Some((to.x, to.y))
            }
            Action::Valve { .. } | Action::Dwell { .. } => None,
        })
        .collect();

    let moves_requested = targets.len();
    let start_ns = gantry.console().elapsed_ns();
    // One line per distinct failure *kind*, with a count and the first target that hit
    // it. A plan whose every move is outside the envelope would otherwise bury the
    // report in two thousand identical lines, and the reader would stop reading.
    let mut failures: Vec<(String, usize, (f64, f64))> = Vec::new();
    for (x, y) in targets {
        if let Err(e) = gantry.move_to(x, y) {
            let kind = e.kind().to_owned();
            match failures.iter_mut().find(|(k, _, _)| *k == kind) {
                Some((_, count, _)) => *count += 1,
                None => failures.push((kind, 1, (x, y))),
            }
        }
    }
    for (kind, count, (x, y)) in failures {
        errors.push(format!("{count} move(s) failed: {kind} — first at ({x:.3}, {y:.3})"));
    }
    let commanded_motion_s = (gantry.console().elapsed_ns().saturating_sub(start_ns)) as f64 / 1e9;

    let transcript: Vec<String> = gantry
        .console()
        .transcript()
        .iter()
        .map(|t| {
            let mark = if t.motive { "!" } else { " " };
            if t.reply.is_empty() {
                format!("{mark} {}", t.sent)
            } else {
                format!("{mark} {} -> {}", t.sent, t.reply)
            }
        })
        .collect();
    let motive_commands = gantry.console().transcript().iter().filter(|t| t.motive).count();

    ZmcDryRunSummary {
        moves_requested,
        moves_accepted: gantry.moves(),
        commands: transcript.len(),
        motive_commands,
        limit_refusals: gantry.console().limit_refusals(),
        commanded_motion_s,
        predicted_throughput: Throughput::predicted(placements, commanded_motion_s).render(),
        scale,
        live_permitted: live_refusals.is_empty(),
        live_refusals,
        racking,
        axis_types,
        limit_inputs,
        transcript_head: transcript.iter().take(TRANSCRIPT_HEAD).cloned().collect(),
        transcript,
        errors,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_link::zmc::gantry::HomingConfig;
    use smt_link::zmc::zbasic::DatumMode;
    use smt_planner::limits::MotionLimits;
    use smt_planner::moves::CoordinatedMove;
    use smt_planner::profile::ProfileKind;
    use smt_planner::program::{CyclePhase, PlannedOp, Pose};

    /// A program of plain X/Y hops, which is all this dry run reads.
    fn program_of(poses: &[Pose]) -> MotionProgram {
        let limits = MotionLimits::conservative_placeholder();
        let mut program = MotionProgram::new();
        let mut from = Pose::new(0.0, 0.0, 0.0, 0.0);
        for to in poses {
            program.push(PlannedOp {
                action: Action::Move(CoordinatedMove::plan(
                    from,
                    *to,
                    &limits,
                    ProfileKind::Trapezoidal,
                )),
                phase: CyclePhase::Idle,
                safety_relevant: false,
                note: "dry-run hop",
            });
            from = *to;
        }
        program
    }

    fn profile() -> MoveProfile {
        MoveProfile { speed_mm_s: 400.0, accel_mm_s2: 4_000.0, decel_mm_s2: 4_000.0 }
    }

    #[test]
    fn an_empty_program_runs_and_still_reports_why_a_live_run_is_refused() {
        let s = zmc_dry_run(&MotionProgram::new(), 0, as_built_config(profile()));
        assert_eq!(s.moves_requested, 0);
        assert!(!s.live_permitted);
        assert!(!s.live_refusals.is_empty());
        assert!(s.racking.contains("NOT FITTED"));
    }

    #[test]
    fn the_report_names_what_each_axis_type_decodes_to() {
        let s = zmc_dry_run(&MotionProgram::new(), 0, as_built_config(profile()));
        assert_eq!(s.axis_types.len(), 3);
        assert!(
            s.axis_types.iter().all(|l| l.contains("EZ index")),
            "axis types were {:?}",
            s.axis_types
        );
    }

    #[test]
    fn the_report_says_loudly_that_no_switch_limit_is_enforced() {
        let s = zmc_dry_run(&MotionProgram::new(), 0, as_built_config(profile()));
        assert!(s.limit_inputs.contains("NOT WIRED"));
        assert!(s.limit_inputs.contains("either end of the chain"));
    }

    #[test]
    fn the_report_always_says_where_pulses_per_mm_came_from() {
        let s = zmc_dry_run(&MotionProgram::new(), 0, as_built_config(profile()));
        assert!(s.scale.contains("100 pulses/mm"), "scale line was {}", s.scale);
        assert!(s.scale.contains("never been checked against a rule"));
    }

    #[test]
    fn the_missing_homing_configuration_is_reported_and_not_hidden() {
        let s = zmc_dry_run(&MotionProgram::new(), 0, as_built_config(profile()));
        assert!(
            s.errors.iter().any(|e| e.starts_with("home:")),
            "homing gap was not reported: {:?}",
            s.errors
        );
    }

    #[test]
    fn a_configured_gantry_costs_the_plans_moves_and_predicts_a_rate() {
        let mut cfg = as_built_config(profile());
        cfg.homing = Some(HomingConfig { mode: DatumMode::IndexOnlyReverse, creep_mm_s: 5.0 });
        cfg.scale = PulseScale::measured(100.0, 1.0, "2026-10-05").expect("positive");
        // Two 100 mm hops, which at 400 mm/s and 4000 mm/s² cost real time.
        let program =
            program_of(&[Pose::new(-100.0, 0.0, 0.0, 0.0), Pose::new(-100.0, -100.0, 0.0, 0.0)]);
        let s = zmc_dry_run(&program, 2, cfg);
        assert_eq!(s.moves_requested, 2);
        assert_eq!(s.moves_accepted, 2, "both plan moves accepted");
        assert!(s.commanded_motion_s > 0.0, "the moves cost no time");
        assert!(s.predicted_throughput.contains("upper bound"));
        assert!(s.commands > 0);
    }

    #[test]
    fn a_target_outside_the_envelope_is_reported_once_and_never_sent() {
        let mut cfg = as_built_config(profile());
        cfg.homing = Some(HomingConfig { mode: DatumMode::IndexOnlyReverse, creep_mm_s: 5.0 });
        let program =
            program_of(&[Pose::new(-900.0, 0.0, 0.0, 0.0), Pose::new(-900.0, 0.0, 0.0, 0.0)]);
        let s = zmc_dry_run(&program, 0, cfg);
        assert_eq!(s.moves_accepted, 0);
        let outside: Vec<_> =
            s.errors.iter().filter(|e| e.contains("outside the configured envelope")).collect();
        assert_eq!(outside.len(), 1, "the same refusal was reported twice: {:?}", s.errors);
    }
}
