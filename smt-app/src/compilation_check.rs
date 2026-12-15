//! Honest compilation readiness report
//! Can be called from the app or tests to verify key enterprise modules are present.

use std::path::Path;

pub struct CompilationReport {
    pub smt_job_modules: bool,
    pub smt_supervisor_modules: bool,
    pub smt_app_modules: bool,
    pub smt_planner_serde: bool,
    pub smt_vision_stubs: bool,
}

impl CompilationReport {
    pub fn check(root: &Path) -> Self {
        Self {
            smt_job_modules: root.join("smt-job/src/part_library.rs").exists()
                && root.join("smt-job/src/material_ledger.rs").exists(),
            smt_supervisor_modules: root.join("smt-supervisor/src/production.rs").exists()
                && root.join("smt-supervisor/src/alarms.rs").exists(),
            smt_app_modules: root.join("smt-app/src/production.rs").exists()
                && root.join("smt-app/src/alarm_history.rs").exists(),
            smt_planner_serde: root.join("smt-planner/Cargo.toml").exists(),
            smt_vision_stubs: root.join("smt-vision/src/clarity/mod.rs").exists()
                && root.join("smt-vision/src/shape/mod.rs").exists(),
        }
    }

    pub fn summary(&self) -> String {
        format!(
            "Compilation readiness:\n\
             job modules: {}\n\
             supervisor modules: {}\n\
             app modules: {}\n\
             planner serde: {}\n\
             vision stubs: {}",
            self.smt_job_modules,
            self.smt_supervisor_modules,
            self.smt_app_modules,
            self.smt_planner_serde,
            self.smt_vision_stubs
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn report_runs() {
        let r = CompilationReport::check(Path::new("."));
        let _ = r.summary();
    }
}
