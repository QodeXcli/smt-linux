use std::sync::Arc;
use tokio::sync::RwLock;
use smt_vision::feeder::{FeederCalibStore, FeederApiState};
use smt_planner::path::PathPlanningBridge;
use smt_job::JobStore;

#[derive(Clone)]
pub struct AppState {
    pub feeder_store: Arc<RwLock<FeederCalibStore>>,
    pub feeder_api: FeederApiState,
    pub planner: Arc<PathPlanningBridge>,
    pub job_store: Arc<RwLock<JobStore>>,
}

impl AppState {
    pub fn new() -> Self {
        let feeder_store = Arc::new(RwLock::new(FeederCalibStore::new("./data/feeders")));
        let job_store = Arc::new(RwLock::new(JobStore::new("./data/jobs.json")));
        Self {
            feeder_store,
            feeder_api: FeederApiState {
                sessions: Arc::new(RwLock::new(std::collections::HashMap::new())),
            },
            planner: Arc::new(PathPlanningBridge::new()),
            job_store,
        }
    }
}
