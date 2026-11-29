//! Deriving a feeder-fetch pick sequence from a [`JobPlan`].
//!
//! A [`FetchStrategy`] turns the plan's enabled placements — expanded across the panel
//! copies — into an ordered [`PickSequence`]: for each physical placement, where to
//! pick (the feeder's machine coordinate) and where to place (the component's
//! board-relative pose composed with its panel copy origin).
//!
//! ## ⚠ Safety and honest scope
//!
//! * **No automatic stop.** The sequence produced here is executed by motion on a real
//!   gantry. The machine's E-stop cuts motor power but needs a person to press it, and
//!   there is no redundant channel, no EDM and no guard interlock
//!   (`smt_contract::safety_state`). Ordering picks does not change that, and nothing
//!   here should be read as a stop guarantee.
//! * **No multi-head batching.** The machine has 8 heads, so a fully optimal sequence
//!   would batch several picks per gantry trip. The program says which: every row carries
//!   a nozzle and a **分组 group** ([`crate::placement::PlaceColumns`]), and rows sharing
//!   a group are what the vendor machine picks together. These strategies still plan
//!   **one pick-place per step** and do not claim multi-pickup — the columns are parsed,
//!   the batching planner is not written. That planner is the next real gain here.
//! * The metric [`PickSequence::feeder_changes`] is a *proxy* for fetch efficiency
//!   (fewer feeder revisits ≈ less travel), not a cycle-time model. It exists so two
//!   strategies can be compared without asserting a wall-clock number.
//!
//! ## Coordinate composition
//!
//! Placement coordinates are board-relative (small, e.g. `-1.24`); panel positions are
//! absolute machine coordinates (e.g. `-118.56`). A physical place location is taken as
//! `panel_origin + placement_offset`. A job with no panel section is treated as one
//! board copy at origin `(0, 0)`, so its place location is the placement coordinate
//! itself. This composition is the natural reading of the two frames and is flagged
//! pending confirmation against a live capture.

use crate::job::JobPlan;

/// One physical pick-and-place: pick from a feeder, place on a board copy.
#[derive(Debug, Clone, PartialEq)]
pub struct PickPlace {
    /// The placement's sequence index in the file.
    pub seq: i64,
    /// The placement's reference designator (`U4`, `R6`, …).
    pub refdes: String,
    /// The footprint half of the component name — the key into the footprint library
    /// (`fzku.txt`), which is what saysable which nozzle the part needs.
    pub footprint: String,
    /// The 1-based panel copy this instance belongs to (1 for a single-board job).
    pub panel_index: i64,
    /// The feeder number to pick from.
    pub feeder: i64,
    /// Pick location X, machine millimetres (from the feeder table). `None` if the
    /// feeder could not be resolved — such a placement still appears in the sequence so
    /// it is never silently dropped, but it carries no pick point.
    pub pick_x_mm: Option<f64>,
    /// Pick location Y, machine millimetres.
    pub pick_y_mm: Option<f64>,
    /// Pick depth, head-board **motor steps** to descend to at the feeder — the
    /// taught depth for (feeder, head, part) from the calibration store
    /// (`smt-calibration`). `None` until taught: a step with a pick XY but no pick
    /// Z is **not pickable** (the head board enforces no travel limit, so no depth
    /// may be guessed). The strategies leave this `None`; `smt_calibration`'s
    /// `apply_calibration` fills it, and refuses the whole pick (all three to
    /// `None`) when the feeder or the depth is uncalibrated.
    pub pick_z_steps: Option<i64>,
    /// Place location X, millimetres: panel origin composed with the placement offset.
    pub place_x_mm: f64,
    /// Place location Y, millimetres.
    pub place_y_mm: f64,
    /// Placement rotation, degrees, as written in the program.
    pub rotation_deg: f64,
    /// 吸嘴号 — the head the program nominates for this placement.
    ///
    /// Carried through so a batching planner can honour the program's own head
    /// assignment, and so it can be *validated* against what is actually fitted rather
    /// than trusted. `0` when the column was absent.
    pub nozzle: i64,
    /// 分组 — the pick batch the program puts this placement in. Placements sharing a
    /// group are what the vendor machine picks together on different heads before one
    /// trip to the board. `0` when the column was absent.
    pub group: i64,
    /// 角度补偿 — signed angle compensation in degrees, as written. Not folded into
    /// [`PickPlace::rotation_deg`]; whoever commands the R axis adds it.
    pub angle_compensation_deg: i64,
}

/// An ordered fetch sequence with a comparison metric.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct PickSequence {
    /// The ordered pick-place steps.
    pub steps: Vec<PickPlace>,
    /// The number of times consecutive steps use a different feeder — a proxy for how
    /// often the gantry must travel to a new feeder. Lower is better.
    pub feeder_changes: usize,
    /// `true` once `smt_calibration::apply_calibration` has run over this sequence
    /// (calibrated picks filled, uncalibrated ones refused). The strategies leave
    /// this `false`: an uncalibrated sequence must never be mistaken for one whose
    /// picks were all verified.
    pub calibrated: bool,
    /// Steps whose pick was refused for lack of calibration (feeder unmeasured,
    /// pick depth untaught, part changed, or frame offset stale). Refused steps
    /// stay in the sequence with `pick_x_mm` / `pick_y_mm` / `pick_z_steps` all
    /// `None`, like an unresolved feeder — never silently dropped, never run on
    /// stale table coordinates.
    pub refused_picks: usize,
}

impl PickSequence {
    fn from_steps(steps: Vec<PickPlace>) -> Self {
        // Count transitions between consecutive steps that use a different feeder,
        // without indexing (workspace lint `indexing_slicing`): carry the previous
        // feeder forward instead.
        let mut feeder_changes = 0;
        let mut prev: Option<i64> = None;
        for step in &steps {
            if prev.is_some_and(|p| p != step.feeder) {
                feeder_changes += 1;
            }
            prev = Some(step.feeder);
        }
        PickSequence { steps, feeder_changes, calibrated: false, refused_picks: 0 }
    }
}

/// A strategy that orders the plan's placements into a [`PickSequence`].
pub trait FetchStrategy {
    /// Produce the pick sequence for a plan.
    fn plan(&self, job: &JobPlan) -> PickSequence;
}

/// Expand every enabled placement across every panel copy into raw, unordered steps.
/// A job with no panel positions yields one copy at origin `(0, 0)`.
fn expand(job: &JobPlan) -> Vec<PickPlace> {
    let mut steps = Vec::new();
    let copies: Vec<(i64, f64, f64)> = if job.panels.is_empty() {
        vec![(1, 0.0, 0.0)]
    } else {
        job.panels.positions().iter().map(|p| (p.index, p.x_mm, p.y_mm)).collect()
    };
    for task in job.enabled_tasks() {
        let (pick_x, pick_y) = match job.feeder_for(task) {
            Some(slot) => (Some(slot.x_mm), Some(slot.y_mm)),
            None => (None, None),
        };
        for &(panel_index, ox, oy) in &copies {
            steps.push(PickPlace {
                seq: task.seq,
                refdes: task.refdes.clone(),
                footprint: task.footprint.clone(),
                panel_index,
                feeder: task.feeder,
                pick_x_mm: pick_x,
                pick_y_mm: pick_y,
                // No pick depth until calibrated: `smt_calibration` fills this
                // (and refuses the pick when it cannot).
                pick_z_steps: None,
                place_x_mm: ox + task.x_mm,
                place_y_mm: oy + task.y_mm,
                rotation_deg: task.rotation_deg,
                nozzle: task.columns.nozzle,
                group: task.columns.group,
                angle_compensation_deg: task.columns.angle_compensation_deg,
            });
        }
    }
    steps
}

/// Faithful baseline: file order of placements, each expanded across the panel copies
/// in file order. This is exactly what the legacy program lists; it is the reference
/// against which any reordering is judged.
#[derive(Debug, Clone, Copy, Default)]
pub struct FileOrder;

impl FetchStrategy for FileOrder {
    fn plan(&self, job: &JobPlan) -> PickSequence {
        PickSequence::from_steps(expand(job))
    }
}

/// Group all picks from the same feeder together, so the gantry visits each feeder once
/// per pass rather than returning to it repeatedly. Within a feeder, steps are ordered
/// by place location (X then Y) as a simple travel-reducing heuristic. This is a
/// heuristic, not a proven optimum, and — per the module note — plans one pick-place per
/// step (no multi-head batching) until the head column is confirmed.
#[derive(Debug, Clone, Copy, Default)]
pub struct GroupByFeeder;

impl FetchStrategy for GroupByFeeder {
    fn plan(&self, job: &JobPlan) -> PickSequence {
        let mut steps = expand(job);
        // Stable sort by feeder, then by place X, then Y. Stability keeps file order as
        // the final tiebreak, so the result is deterministic.
        steps.sort_by(|a, b| {
            a.feeder
                .cmp(&b.feeder)
                .then(total_cmp(a.place_x_mm, b.place_x_mm))
                .then(total_cmp(a.place_y_mm, b.place_y_mm))
        });
        PickSequence::from_steps(steps)
    }
}

/// Total order on `f64` for sorting place coordinates (finite in practice; `total_cmp`
/// keeps it well-defined even if not).
fn total_cmp(a: f64, b: f64) -> core::cmp::Ordering {
    a.total_cmp(&b)
}

/// The number of feeder changes a naive file-order pass would incur, exposed so callers
/// can quantify what a reordering saved without building the sequence twice.
#[must_use]
pub fn file_order_feeder_changes(job: &JobPlan) -> usize {
    FileOrder.plan(job).feeder_changes
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::job::JobPlan;

    // Two feeders, placements interleaved in file order so a naive pass revisits feeders.
    const INTERLEAVED: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,1.0,1.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
        2,0201/C1uF,2.0,2.0,0,18,4,2,0,运行,试贴,读取,删除,上移,下移,False,C1,\r\n\
        3,0201/R4K7,3.0,3.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R2,\r\n\
        4,0201/C1uF,4.0,4.0,0,18,4,2,0,运行,试贴,读取,删除,上移,下移,False,C2,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        18,0201/C1uF,0201,-200.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";

    #[test]
    fn file_order_preserves_the_program_and_composes_places() {
        let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
        let seq = FileOrder.plan(&job);
        assert_eq!(seq.steps.len(), 4);
        assert_eq!(seq.steps[0].refdes, "R1");
        // Single-board job: place = placement coordinate; pick = feeder coordinate.
        assert_eq!(seq.steps[0].place_x_mm, 1.0);
        assert_eq!(seq.steps[0].pick_x_mm, Some(-100.0));
        // R1,C1,R2,C2 => feeder 16,18,16,18 => three changes.
        assert_eq!(seq.feeder_changes, 3);
    }

    #[test]
    fn group_by_feeder_reduces_feeder_changes() {
        let job = JobPlan::parse(INTERLEAVED.as_bytes()).expect("parses");
        let grouped = GroupByFeeder.plan(&job);
        assert_eq!(grouped.steps.len(), 4);
        // All feeder-16 picks first, then all feeder-18 => exactly one change.
        assert_eq!(grouped.feeder_changes, 1);
        assert!(grouped.feeder_changes < file_order_feeder_changes(&job));
        // Order within feeder 16 is by place X: R1 (x=1) before R2 (x=3).
        assert_eq!(grouped.steps[0].feeder, 16);
        assert_eq!(grouped.steps[0].refdes, "R1");
        assert_eq!(grouped.steps[1].refdes, "R2");
    }

    #[test]
    fn placements_expand_across_panel_copies() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,16,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
            ===***拼板数据***===\r\n\
            1,10.0,20.0,修改,False,\r\n\
            2,30.0,40.0,修改,False,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        let seq = FileOrder.plan(&job);
        assert_eq!(seq.steps.len(), 2, "one placement x two panel copies");
        // Copy 1 origin (10,20) + offset (1,1) = (11,21); copy 2 => (31,41).
        assert_eq!((seq.steps[0].place_x_mm, seq.steps[0].place_y_mm), (11.0, 21.0));
        assert_eq!((seq.steps[1].place_x_mm, seq.steps[1].place_y_mm), (31.0, 41.0));
        assert_eq!(seq.steps[1].panel_index, 2);
    }

    #[test]
    fn an_unresolved_feeder_still_appears_without_a_pick_point() {
        let text = "===***贴放文件***===\r\n\
            1,0201/R4K7,1.0,1.0,0,99,4,2,0,运行,试贴,读取,删除,上移,下移,False,R1,\r\n\
            ===***飞达坐标数据***===\r\n\
            16,0201/R4K7,0201,-100.0,-400.0,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n";
        let job = JobPlan::parse(text.as_bytes()).expect("parses");
        let seq = FileOrder.plan(&job);
        assert_eq!(seq.steps.len(), 1);
        assert_eq!(seq.steps[0].pick_x_mm, None, "missing feeder => no pick point, not dropped");
    }
}
