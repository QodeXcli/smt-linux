//! The top-level planner: a job plus a pick sequence becomes a motion program.
//!
//! [`Planner::plan`] walks the pick sequence, builds each placement's cycle
//! ([`crate::cycle`]), and concatenates them into one [`MotionProgram`], carrying the
//! pose forward so consecutive cycles are joined by real moves rather than teleports.
//!
//! Everything it could not do cleanly comes back as a [`PlanDefect`] rather than being
//! silently dropped or papered over with an invented value.
//!
//! ## ⚠ Safety
//!
//! [`PlanDefect::LimitsNotAuthoritative`] is raised whenever the plan was built on
//! [`MotionLimits::conservative_placeholder`]. Nothing automatic catches a plan built on
//! guessed limits — the E-stop stops the motors, but only once a person has seen the
//! gantry heading for its end stop. A plan carrying that defect must not drive the real
//! machine; it exists for simulation and review.

use smt_job::fetch::PickSequence;
use smt_job::JobPlan;

use crate::cycle::{build_cycle, CycleParamProblem, CycleParams, CycleSkip};
use crate::limits::MotionLimits;
use crate::program::{MotionProgram, Pose};

/// Something the planner could not do cleanly. None of these stop planning; they are
/// collected so an operator sees every problem at once.
#[derive(Debug, Clone, PartialEq)]
pub enum PlanDefect {
    /// The plan was built on non-authoritative (placeholder) motion limits. ⚠ Such a
    /// plan must not drive the real machine.
    LimitsNotAuthoritative,
    /// A cycle parameter is inconsistent (safe height, purge window).
    CycleParam(CycleParamProblem),
    /// A placement was skipped because it could not be turned into a cycle.
    Skipped(CycleSkip),
    /// The job itself carried defects (unresolved feeders, part mismatches). Repeated
    /// here so a plan review does not have to go back to the job.
    JobDefect(smt_job::JobDefect),
}

/// A planned run: the program, the checkpointable start pose, and every defect found.
#[derive(Debug, Clone)]
pub struct Plan {
    /// The motion program.
    pub program: MotionProgram,
    /// The pose the program assumes the machine starts in.
    pub start_pose: Pose,
    /// The pose the machine is left in.
    pub end_pose: Pose,
    /// Everything that could not be planned cleanly.
    pub defects: Vec<PlanDefect>,
    /// How many placements produced a cycle.
    pub placed: usize,
}

impl Plan {
    /// `true` when the plan is fit to drive the real machine: authoritative limits, no
    /// cycle-parameter problems, and nothing skipped. A plan that is not ready is still
    /// useful for simulation and review.
    #[must_use]
    pub fn is_production_ready(&self) -> bool {
        self.defects.is_empty()
    }
}

/// Plans a job into motion.
#[derive(Debug, Clone, Copy)]
pub struct Planner {
    /// Motion limits in force.
    pub limits: MotionLimits,
    /// The cycle parameters (Z heights, dwells, profile shape).
    pub cycle: CycleParams,
}

impl Planner {
    /// Build a planner.
    #[must_use]
    pub fn new(limits: MotionLimits, cycle: CycleParams) -> Self {
        Planner { limits, cycle }
    }

    /// Plan a job's pick sequence into one motion program.
    ///
    /// The feeder's pick rotation is looked up per placement from the job's feeder
    /// table; when a feeder carries no angle the nozzle is not pre-rotated (no angle is
    /// invented).
    #[must_use]
    pub fn plan(&self, job: &JobPlan, sequence: &PickSequence, start_pose: Pose) -> Plan {
        let mut defects = Vec::new();
        if !self.limits.is_authoritative() {
            defects.push(PlanDefect::LimitsNotAuthoritative);
        }
        for p in self.cycle.problems() {
            defects.push(PlanDefect::CycleParam(p));
        }
        for d in &job.defects {
            defects.push(PlanDefect::JobDefect(d.clone()));
        }

        let mut program = MotionProgram::new();
        let mut cursor = start_pose;
        let mut placed = 0;

        for step in &sequence.steps {
            // The feeder's pick angle (column 5, vendor 角度补偿 — uniformly
            // 0° in the real data). Until 2026-11-30 this read column 6, the
            // legacy pick depth, and the planner rotated -15..-27° at pick.
            let pick_angle = job.feeders.get(step.feeder).map(|f| f.pick_angle_deg);
            match build_cycle(step, pick_angle, &self.cycle, &self.limits, cursor) {
                Ok(cycle) => {
                    cursor = cycle.end_pose;
                    program.extend(cycle.ops);
                    placed += 1;
                }
                Err(skip) => defects.push(PlanDefect::Skipped(skip)),
            }
        }

        Plan { program, start_pose, end_pose: cursor, defects, placed }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::profile::ProfileKind;
    use smt_contract::time::DurationNs;
    use smt_job::fetch::{FetchStrategy, FileOrder};

    const JOB: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,1.0,1.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        2,0201/C1uF,2.0,2.0,90,18,4,2,0,运行,试贴,读取,删除,上移,下移,False,C1,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        18,0201/C1uF,0201,-200.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

    fn good_params() -> CycleParams {
        CycleParams {
            safe_z_mm: 0.0,
            pick_z_mm: 12.0,
            place_z_mm: 10.0,
            settle: DurationNs::from_millis_f64(30.0).unwrap(),
            purge: DurationNs::from_millis_f64(120.0).unwrap(),
            profile: ProfileKind::SCurve,
        }
    }

    #[test]
    fn plans_every_placement_and_advances_the_pose() {
        let job = JobPlan::parse(JOB.as_bytes()).expect("job parses");
        let seq = FileOrder.plan(&job);
        let planner = Planner::new(MotionLimits::conservative_placeholder(), good_params());
        let plan = planner.plan(&job, &seq, Pose::new(0.0, 0.0, 0.0, 0.0));

        assert_eq!(plan.placed, 2, "both placements planned");
        assert!(plan.program.duration() > 0.0);
        assert!(plan.program.safety_relevant_count() > 0, "valves and descents are flagged");
        // Ends over the last placement at safe height and its rotation.
        assert!((plan.end_pose.x - 2.0).abs() < 1e-9);
        assert_eq!(plan.end_pose.r, 90.0);
    }

    #[test]
    fn placeholder_limits_make_the_plan_non_production() {
        let job = JobPlan::parse(JOB.as_bytes()).expect("job parses");
        let seq = FileOrder.plan(&job);
        let planner = Planner::new(MotionLimits::conservative_placeholder(), good_params());
        let plan = planner.plan(&job, &seq, Pose::new(0.0, 0.0, 0.0, 0.0));
        assert!(
            plan.defects.contains(&PlanDefect::LimitsNotAuthoritative),
            "a placeholder-limit plan must never look production-ready"
        );
        assert!(!plan.is_production_ready());
    }

    #[test]
    fn an_unresolved_feeder_is_reported_not_dropped() {
        // Placement on feeder 99, which the table does not carry.
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,99,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("job parses");
        let seq = FileOrder.plan(&job);
        let planner = Planner::new(MotionLimits::conservative_placeholder(), good_params());
        let plan = planner.plan(&job, &seq, Pose::new(0.0, 0.0, 0.0, 0.0));
        assert_eq!(plan.placed, 0);
        assert!(plan.defects.iter().any(|d| matches!(d, PlanDefect::Skipped(_))));
        // The job's own defect is surfaced in the plan too.
        assert!(plan.defects.iter().any(|d| matches!(d, PlanDefect::JobDefect(_))));
    }
}
