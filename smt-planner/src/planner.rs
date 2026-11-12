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

use std::collections::BTreeSet;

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
    /// A placement was skipped because its feeder's 角度补偿 angle compensation (column 5)
    /// is empty or not a number. The nozzle's rotation at the pick is the reference the
    /// placement angle is turned from, and without one the pick would happen at whatever
    /// rotation the previous placement left the nozzle at, which turns the part by that
    /// placement's angle. No compensation is invented for it.
    AngleCompensationMissing {
        /// The placement sequence index.
        seq: i64,
        /// The reference designator.
        refdes: String,
        /// The feeder number.
        feeder: i64,
    },
    /// A feeder's 角度补偿 angle compensation is not zero. It is applied at the pick, but
    /// which way a positive compensation turns the nozzle on this machine is unmeasured
    /// (the contract's `fdsj.txt:slot.angle_comp` gap, which also says a compensation is
    /// never applied to a commanded angle until it is), so a plan carrying this is not
    /// production-ready and must not drive the real machine. Reported once per feeder.
    AngleCompensationSignUnmeasured {
        /// The feeder number.
        feeder: i64,
        /// The compensation as written, degrees.
        angle_comp_deg: f64,
    },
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
    /// The nozzle's rotation at the pick is the feeder's 角度补偿 angle compensation
    /// (column 5 of the feeder table, normally `0`), looked up per placement. Column 6
    /// beside it is the 取料高度 pick height in the old Z frame and is never read here:
    /// it used to arrive under the name of a pick angle, which turned the nozzle by a Z
    /// height.
    ///
    /// A feeder whose compensation is empty skips its placements with
    /// [`PlanDefect::AngleCompensationMissing`]: no angle is invented, and picking at the
    /// rotation the previous placement left would turn the part by that placement's angle.
    /// A non-zero compensation is applied, and raises
    /// [`PlanDefect::AngleCompensationSignUnmeasured`] for its feeder, because which way a
    /// positive compensation turns the nozzle on this machine is unmeasured.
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
        let mut unmeasured_reported = BTreeSet::new();

        for step in &sequence.steps {
            // A feeder missing from the table has no pick location either, and build_cycle
            // reports that; one that is there must give the pick its reference rotation.
            let pick_angle = match job.feeders.get(step.feeder) {
                None => None,
                Some(f) => match f.angle_comp_deg {
                    Some(c) if c.is_finite() => {
                        if c != 0.0 && unmeasured_reported.insert(step.feeder) {
                            defects.push(PlanDefect::AngleCompensationSignUnmeasured {
                                feeder: step.feeder,
                                angle_comp_deg: c,
                            });
                        }
                        Some(c)
                    }
                    _ => {
                        defects.push(PlanDefect::AngleCompensationMissing {
                            seq: step.seq,
                            refdes: step.refdes.clone(),
                            feeder: step.feeder,
                        });
                        continue;
                    }
                },
            };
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
    use crate::program::Action;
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

    /// The nozzle's rotation at each feeder, in plan order: the end of every "descend to
    /// pick" move.
    fn pick_rotations(plan: &Plan) -> Vec<f64> {
        plan.program
            .ops
            .iter()
            .filter_map(|op| match &op.action {
                Action::Move(m) if op.note == "descend to pick" => Some(m.to().r),
                _ => None,
            })
            .collect()
    }

    fn plan_text(text: &str) -> Plan {
        let job = JobPlan::parse(text.as_bytes()).expect("job parses");
        let seq = FileOrder.plan(&job);
        let planner = Planner::new(MotionLimits::conservative_placeholder(), good_params());
        planner.plan(&job, &seq, Pose::new(0.0, 0.0, 0.0, 7.0))
    }

    /// R1 placed at 90 degrees from feeder 16, then C1 at 0 from feeder 18, each feeder row
    /// with the given column 5 and the pick height -25 beside it.
    fn plan_two(comp16: &str, comp18: &str) -> Plan {
        plan_text(&format!(
            "===***贴放文件***===\r\n\
             1,0201/R4K7,1.0,1.0,90,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
             2,0201/C1uF,2.0,2.0,0,18,4,2,0,运行,试贴,读取,删除,上移,下移,False,C1,\r\n\
             ===***飞达坐标数据***===\r\n\
             16,0201/R4K7,0201,-100.0,-400.0,{comp16},-25,50,False,False,运行,打开,校正,模板,4,\r\n\
             18,0201/C1uF,0201,-200.0,-400.0,{comp18},-25,50,False,False,运行,打开,校正,模板,4,\r\n"
        ))
    }

    fn sign_unmeasured(plan: &Plan) -> Vec<(i64, f64)> {
        plan.defects
            .iter()
            .filter_map(|d| match d {
                PlanDefect::AngleCompensationSignUnmeasured { feeder, angle_comp_deg } => {
                    Some((*feeder, *angle_comp_deg))
                }
                _ => None,
            })
            .collect()
    }

    #[test]
    fn the_pick_rotation_is_the_angle_compensation_never_the_pick_height() {
        // Column 5 is 角度补偿 (0 here), column 6 is the 取料高度 pick height (-25). Both
        // picks turn the nozzle to 0, not to -25, and the second does not keep the 90 the
        // first placement left it at.
        let plan = plan_two("0", "0");
        assert_eq!(pick_rotations(&plan), vec![0.0, 0.0]);
        assert!(sign_unmeasured(&plan).is_empty(), "a zero compensation turns nothing");

        let plan = plan_two("1.5", "0");
        assert_eq!(pick_rotations(&plan), vec![1.5, 0.0], "a non-zero compensation is what turns");
    }

    #[test]
    fn a_non_zero_compensation_makes_the_plan_non_production_once_per_feeder() {
        // Which way a positive compensation turns the nozzle is unmeasured, so a plan that
        // applies one must not drive the machine. Two placements on the one feeder say so
        // once.
        let plan = plan_text(
            "===***贴放文件***===\r\n\
             1,0201/R4K7,1.0,1.0,90,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
             2,0201/R4K7,2.0,2.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
             ===***飞达坐标数据***===\r\n\
             16,0201/R4K7,0201,-100.0,-400.0,-2.5,-25,50,False,False,运行,打开,校正,模板,4,\r\n",
        );
        assert_eq!(plan.placed, 2, "the compensation is applied, not refused");
        assert_eq!(pick_rotations(&plan), vec![-2.5, -2.5]);
        assert_eq!(sign_unmeasured(&plan), vec![(16, -2.5)]);
        assert!(!plan.is_production_ready());
    }

    #[test]
    fn a_feeder_with_no_compensation_is_skipped_never_picked_at_the_last_rotation() {
        // R1 is placed at 90 from feeder 16; feeder 18's column 5 is empty. Picking C1 at
        // the 90 R1 left would place it 90 degrees off its CAD angle of 0, so C1 is skipped
        // and says why, and no compensation is invented for it.
        for comp18 in ["", "NaN"] {
            let plan = plan_two("0", comp18);
            assert_eq!(plan.placed, 1, "column 5 {comp18:?}");
            assert_eq!(pick_rotations(&plan), vec![0.0], "column 5 {comp18:?}");
            assert!(
                plan.defects.contains(&PlanDefect::AngleCompensationMissing {
                    seq: 2,
                    refdes: "C1".into(),
                    feeder: 18,
                }),
                "column 5 {comp18:?}: {:?}",
                plan.defects
            );
            assert!(!plan.is_production_ready());
        }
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
