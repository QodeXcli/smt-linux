//! Integration test against a real exported `lswj.txt`, redacted of its embedded
//! Windows account path before it entered the repository (see the fixture header). This
//! is the file the machine actually runs; the counts and the clean cross-check below are
//! the real program's, not a synthetic one's.

use smt_job::fetch::{FetchStrategy, FileOrder, GroupByFeeder};
use smt_job::JobPlan;

const REAL: &[u8] = include_bytes!("fixtures/lswj-sample.txt");

#[test]
fn parses_the_real_board_program() {
    let job = JobPlan::parse(REAL).expect("the real file parses");

    // 13 placements, 4 of them enabled; 80 positioned feeder slots, 8 loaded; 40 panel
    // copies. These are the real program's numbers.
    assert_eq!(job.tasks.len(), 13, "placement rows");
    assert_eq!(job.enabled_count(), 4, "enabled placements");
    assert_eq!(job.feeders.slots().len(), 80, "positioned feeder slots");
    // 9 feeders carry a label: 8 in column 1, plus feeder 32 whose package sits in
    // column 2 with column 1 blank. Both count as loaded.
    assert_eq!(job.feeders.loaded_count(), 9, "labelled feeders");
    assert_eq!(job.panels.len(), 40, "panel copies");
    assert_eq!(job.total_placements(), 4 * 40, "enabled x panel copies");

    // The four enabled placements resolve cleanly to loaded feeders of the right part
    // (feeder 27 is package-only and simply cannot be part-checked). So no defects.
    assert!(job.defects.is_empty(), "real program cross-checks clean: {:?}", job.defects);
}

#[test]
fn the_embedded_account_path_was_redacted() {
    let job = JobPlan::parse(REAL).expect("parses");
    // The 其他数据 trailer embedded a Windows path; the scrubber must have fired, and no
    // field may still carry an account path.
    assert!(job.other.redactions() >= 1, "the machine path must be redacted");
    for row in job.other.rows() {
        for field in row {
            assert!(!field.contains("Users"), "no account path may survive: {field:?}");
        }
    }
}

#[test]
fn grouping_by_feeder_never_increases_feeder_changes() {
    let job = JobPlan::parse(REAL).expect("parses");
    let naive = FileOrder.plan(&job).feeder_changes;
    let grouped = GroupByFeeder.plan(&job).feeder_changes;
    assert!(grouped <= naive, "grouping should not be worse: {grouped} vs {naive}");
    // Both strategies place every physical component.
    assert_eq!(FileOrder.plan(&job).steps.len(), job.total_placements());
    assert_eq!(GroupByFeeder.plan(&job).steps.len(), job.total_placements());
}
