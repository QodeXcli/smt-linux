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

    // 13 placements, **9 of them placed**; 80 positioned feeder slots; 40 panel copies.
    // These are the real program's numbers.
    //
    // ⚠ This was asserted as 4 until the vendor UI was photographed. Column 15 is 不贴片
    // ("do not place"), so the 4 rows carrying `True` — U4, U3, U2 and the CONN-SMD — are
    // the ones the operator EXCLUDED, and the 9 carrying `False` are placed. The old
    // reading had it exactly inverted (`docs/VENDOR-APP-FEATURES.md` §2.1).
    assert_eq!(job.tasks.len(), 13, "placement rows");
    assert_eq!(job.enabled_count(), 9, "placed rows (13 minus the 4 marked 不贴片)");
    assert_eq!(
        job.tasks.iter().filter(|t| t.do_not_place).count(),
        4,
        "rows the operator marked do-not-place"
    );
    assert_eq!(job.feeders.slots().len(), 80, "positioned feeder slots");
    // 9 feeders carry a label: 8 in column 1, plus feeder 32 whose package sits in
    // column 2 with column 1 blank. Both count as loaded.
    assert_eq!(job.feeders.loaded_count(), 9, "labelled feeders");
    assert_eq!(job.panels.len(), 40, "panel copies");
    assert_eq!(job.total_placements(), 9 * 40, "placed rows x panel copies");

    // The placed rows resolve cleanly to loaded feeders of the right part (a
    // package-only feeder simply cannot be part-checked). So no defects.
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
