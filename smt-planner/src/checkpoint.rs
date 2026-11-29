//! Sampling a motion program into a checkpoint stream.
//!
//! The firmware interpolates locally between streamed checkpoints (the Grbl/LinuxCNC
//! pattern in `CLAUDE.md`), so the host's job is to emit `(t, pose)` setpoints far
//! enough ahead to keep the buffer full. This module produces those setpoints in
//! **engineering units** — millimetres, degrees, seconds.
//!
//! ## What is deliberately not done here
//!
//! Converting millimetres to step counts and seconds to firmware ticks needs
//! steps-per-millimetre and the tick rate — real, per-machine calibration this crate
//! does not have. Inventing them would be a fabricated calibration, so the conversion
//! belongs downstream (the app/link layer, from a validated profile). A
//! [`PlannedCheckpoint`] is therefore *not* a `smt_firmware::trajectory::Checkpoint`; it
//! is what one is built from.
//!
//! Valve commands are not part of the checkpoint stream: they are discrete commands
//! dispatched at their own program time, not interpolated positions. Sample times still
//! advance across them (a valve command is instantaneous) and across dwells (where the
//! pose is simply held), so a checkpoint's `t_s` always matches program time.

use crate::program::{Action, MotionProgram, Pose};

/// One streamed setpoint in engineering units.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PlannedCheckpoint {
    /// Time from the start of the program, seconds.
    pub t_s: f64,
    /// Target pose at that time.
    pub pose: Pose,
}

/// Sample a program into checkpoints spaced at most `dt` seconds apart.
///
/// `start_pose` is where the machine is when the program begins. Each move is sampled at
/// `dt`, always including its exact end time so the stream lands precisely on target;
/// dwells emit a held-pose checkpoint at their end. A non-positive or non-finite `dt`
/// yields an empty stream rather than looping forever.
#[must_use]
pub fn sample(program: &MotionProgram, start_pose: Pose, dt: f64) -> Vec<PlannedCheckpoint> {
    let mut out = Vec::new();
    if !dt.is_finite() || dt <= 0.0 {
        return out;
    }
    let mut t0 = 0.0_f64;
    let mut pose = start_pose;
    out.push(PlannedCheckpoint { t_s: 0.0, pose });

    for op in &program.ops {
        match &op.action {
            Action::Move(m) => {
                let d = m.duration();
                if d <= 0.0 {
                    pose = m.to();
                    out.push(PlannedCheckpoint { t_s: t0, pose });
                    continue;
                }
                let steps = (d / dt).ceil() as usize;
                for i in 1..=steps {
                    let local = (dt * i as f64).min(d);
                    out.push(PlannedCheckpoint { t_s: t0 + local, pose: m.pose_at(local) });
                }
                pose = m.to();
                t0 += d;
            }
            Action::Dwell { seconds } => {
                let s = seconds.max(0.0);
                if s <= 0.0 {
                    continue;
                }
                // Subdivide the hold at `dt` as well. Emitting only one checkpoint at the
                // end would leave a gap longer than `dt` across a settle or purge pulse,
                // starving the firmware's buffer exactly where the part is most fragile.
                let steps = (s / dt).ceil() as usize;
                for i in 1..=steps {
                    let local = (dt * i as f64).min(s);
                    out.push(PlannedCheckpoint { t_s: t0 + local, pose });
                }
                t0 += s;
            }
            Action::Valve { .. } => {
                // Instantaneous; no time advance, no pose change.
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cycle::{build_cycle, CycleParams};
    use crate::limits::MotionLimits;
    use crate::profile::ProfileKind;
    use crate::program::{MotionProgram, PlannedOp};
    use smt_contract::time::DurationNs;
    use smt_job::fetch::PickPlace;

    fn program() -> (MotionProgram, Pose) {
        let start = Pose::new(0.0, 0.0, 0.0, 0.0);
        let step = PickPlace {
            seq: 1,
            refdes: "U4".into(),
            footprint: "0805C".into(),
            panel_index: 1,
            feeder: 27,
            pick_x_mm: Some(-80.0),
            pick_y_mm: Some(-400.0),
            pick_z_steps: None,
            place_x_mm: 1.0,
            place_y_mm: -1.0,
            rotation_deg: 90.0,
            nozzle: 1,
            group: 0,
            angle_compensation_deg: 0,
        };
        let params = CycleParams {
            safe_z_mm: 0.0,
            pick_z_mm: 12.0,
            place_z_mm: 10.0,
            settle: DurationNs::from_millis_f64(30.0).unwrap(),
            purge: DurationNs::from_millis_f64(120.0).unwrap(),
            profile: ProfileKind::SCurve,
        };
        let c = build_cycle(
            &step,
            Some(-25.0),
            &params,
            &MotionLimits::conservative_placeholder(),
            start,
        )
        .expect("cycle builds");
        let mut p = MotionProgram::new();
        p.extend(c.ops);
        (p, start)
    }

    #[test]
    fn checkpoint_times_are_monotonic_and_reach_program_duration() {
        let (p, start) = program();
        let cps = sample(&p, start, 0.01);
        assert!(cps.len() > 10);
        let mut prev = -1.0;
        for c in &cps {
            assert!(c.t_s >= prev - 1e-12, "times monotonic: {} after {}", c.t_s, prev);
            prev = c.t_s;
        }
        let last: &PlannedCheckpoint = cps.last().unwrap();
        assert!(
            (last.t_s - p.duration()).abs() < 1e-6,
            "stream ends at program duration: {} vs {}",
            last.t_s,
            p.duration()
        );
    }

    #[test]
    fn spacing_never_exceeds_dt() {
        let (p, start) = program();
        let dt = 0.02;
        let cps = sample(&p, start, dt);
        for w in cps.windows(2) {
            assert!(w[1].t_s - w[0].t_s <= dt + 1e-9, "gap {} exceeds dt", w[1].t_s - w[0].t_s);
        }
    }

    #[test]
    fn a_non_positive_dt_yields_no_checkpoints() {
        let (p, start) = program();
        assert!(sample(&p, start, 0.0).is_empty());
        assert!(sample(&p, start, f64::NAN).is_empty());
    }

    #[test]
    fn an_empty_program_yields_just_the_start_pose() {
        let p = MotionProgram::new();
        let start = Pose::new(1.0, 2.0, 3.0, 4.0);
        let cps = sample(&p, start, 0.01);
        assert_eq!(cps.len(), 1);
        assert_eq!(cps[0].pose, start);
        let _ = PlannedOp::duration; // keep the import meaningful
    }
}
