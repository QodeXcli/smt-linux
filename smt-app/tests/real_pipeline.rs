//! End-to-end against the real exported files: the redacted `lswj.txt` board program and
//! the migration fixtures. This is the whole chain the CLI runs, minus argument parsing —
//! so if it passes, the app does what the report claims with the machine's own data.

use smt_app::config::AppConfig;
use smt_app::gates::{self, GateInputs};
use smt_app::pipeline::{self, Strategy};

const JOB: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../smt-job/tests/fixtures/lswj-sample.txt");
const PARAMS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../smt-migration/tests/fixtures");

fn config() -> AppConfig {
    AppConfig::from_toml(&format!(
        r#"
params_dir = "{PARAMS}"
job_file = "{JOB}"

[cycle]
safe_z_mm = 0.0
pick_z_mm = 12.0
place_z_mm = 11.5
settle_ms = 60
purge_ms = 100
"#
    ))
    .expect("config parses")
}

#[test]
fn the_real_board_program_flows_to_a_plan() {
    let cfg = config();
    let job = pipeline::load_job(&cfg.job_file).expect("real job parses");
    let js = pipeline::summarize_job(&job);
    // 9 placed, not 4: column 15 is 不贴片 "do not place", so `True` marks the EXCLUDED
    // rows (`docs/VENDOR-APP-FEATURES.md` §2.1).
    assert_eq!((js.tasks, js.enabled, js.panel_copies, js.total_placements), (13, 9, 40, 360));
    assert!(js.defects.is_empty(), "real program cross-checks clean: {:?}", js.defects);
    assert!(js.redactions >= 1, "the trailer's account path must have been scrubbed");

    let planned = pipeline::build_plan(&cfg, &job, Strategy::GroupByFeeder).expect("plans");
    assert!(!planned.limits.is_authoritative(), "no limits section => placeholder");
    assert!(
        !planned.plan.is_production_ready(),
        "a plan on placeholder limits must never read as production-ready"
    );
    assert!(planned.summary.defects.iter().any(|d| d.contains("LimitsNotAuthoritative")));
    assert_eq!(planned.summary.placed, 360, "every physical placement produced a cycle");
    assert!(planned.summary.duration_s > 0.0);
    assert!(planned.summary.checkpoints > 0);
    assert!(planned.summary.feeder_changes <= planned.summary.feeder_changes_file_order);
}

#[test]
fn readiness_on_the_real_files_is_not_ready_with_reasons() {
    let r = pipeline::readiness(&config()).expect("fixtures load");
    assert!(!r.ready, "migrated data alone can never freeze a profile");
    assert!(!r.blockers.is_empty(), "NOT READY must come with the list of blockers");
}

#[test]
fn dry_run_refuses_to_arm_and_honours_stop() {
    let d = pipeline::dry_run(4);
    assert_eq!(d.cycles, 4);
    // Motion/perception/configuration/evidence proofs are NotProduced, so the contract
    // is Invalid and arming must be refused — the safety chain doing its job.
    assert_ne!(d.final_state, "Armed", "arming must be refused on unproduced proofs");
    assert!(d.stop_issued, "an operator stop is always honoured");
    assert!(d.command_log.iter().any(|l| l.contains("acknowledge-residuals")));
    assert!(d.command_log.iter().any(|l| l.contains("\"arm\"")));
    assert!(d.link.contains("LinkProof"), "link proof was measured over loopback");
}

#[test]
fn as_built_gates_refuse_a_real_run() {
    let cfg = config();
    let job = pipeline::load_job(&cfg.job_file).unwrap();
    let planned = pipeline::build_plan(&cfg, &job, Strategy::FileOrder).unwrap();
    let inputs = GateInputs {
        limits_authoritative: planned.limits.is_authoritative(),
        cycle_params_consistent: planned.cycle.problems().is_empty(),
        plan_ready: Some(planned.plan.is_production_ready()),
        transport_configured: !cfg.serial.port.is_empty(),
        ..Default::default()
    };
    let verdicts = gates::evaluate(&inputs);
    assert!(verdicts.iter().any(|g| !g.passed), "as built, a real run is refused");
    assert!(!verdicts.iter().find(|g| g.gate == "limits_authoritative").unwrap().passed);
    assert!(!verdicts.iter().find(|g| g.gate == "residuals_acknowledged").unwrap().passed);
    // The one thing that IS consistent: the cycle params in this config.
    assert!(verdicts.iter().find(|g| g.gate == "cycle_params_consistent").unwrap().passed);
}
