use std::sync::Arc;
use tokio::sync::RwLock;
use smt_vision::feeder::{FeederCalibStore, FeederApiState};
use smt_planner::path::PathPlanningBridge;

#[derive(Clone)]
pub struct AppState {
    pub feeder_store: Arc<RwLock<FeederCalibStore>>,
    pub feeder_api: FeederApiState,
    pub planner: Arc<PathPlanningBridge>,
}

impl AppState {
    pub fn new() -> Self {
        let feeder_store = Arc::new(RwLock::new(FeederCalibStore::new("./data/feeders")));
        Self {
            feeder_store,
            feeder_api: FeederApiState {
                sessions: Arc::new(RwLock::new(std::collections::HashMap::new())),
            },
            planner: Arc::new(PathPlanningBridge::new()),
        }
    }
}
