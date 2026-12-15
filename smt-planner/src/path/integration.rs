//! اتصال مستقیم به Job و Supervisor

use crate::path::{HybridPathOptimizer, AdvancedGeneticAlgorithm, TimeModel, BoardTimeEstimate};
use crate::path::individual::Individual;

/// سیاست قطعات نصب‌نشده
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub enum UnplacedPolicy {
    AskUser,
    AutoRetryOnce,
    FailImmediately,
}

#[derive(Debug, Clone)]
pub struct BoardCyclePlan {
    pub sequence: Vec<usize>,
    pub estimate: BoardTimeEstimate,
    pub policy: UnplacedPolicy,
}

/// پل بین Planner و Supervisor
pub struct PathPlanningBridge {
    pub hybrid: HybridPathOptimizer,
    pub advanced_ga: AdvancedGeneticAlgorithm,
}

impl PathPlanningBridge {
    pub fn new() -> Self {
        let model = TimeModel::default();
        Self {
            hybrid: HybridPathOptimizer::new(model.clone()),
            advanced_ga: AdvancedGeneticAlgorithm::new(model),
        }
    }

    /// برنامه‌ریزی کامل یک برد از روی تعداد قطعات
    pub fn plan_board(&self, placement_count: usize, use_advanced: bool) -> BoardCyclePlan {
        let best = if use_advanced && placement_count > 30 {
            self.advanced_ga.run(placement_count, None)
        } else {
            self.hybrid.optimize(placement_count)
        };

        let estimate = BoardTimeEstimate {
            total_seconds: best.fitness,
            placement_count,
            sequence: best.sequence.clone(),
            algorithm: if use_advanced { "Advanced-GA+SA".into() } else { "Hybrid-NN-2Opt-GA".into() },
        };

        BoardCyclePlan {
            sequence: best.sequence,
            estimate,
            policy: UnplacedPolicy::AutoRetryOnce, // پیش‌فرض صنعتی
        }
    }

    /// تصمیم Supervisor پس از اتمام سیکل
    pub fn decide_after_cycle(
        &self,
        plan: &BoardCyclePlan,
        failed_indices: &[usize],
    ) -> SupervisorAction {
        if failed_indices.is_empty() {
            return SupervisorAction::BoardPassed;
        }

        match plan.policy {
            UnplacedPolicy::AskUser => SupervisorAction::AskOperator { failed: failed_indices.to_vec() },
            UnplacedPolicy::AutoRetryOnce => SupervisorAction::RetryOnce { failed: failed_indices.to_vec() },
            UnplacedPolicy::FailImmediately => SupervisorAction::BoardFailed { failed: failed_indices.to_vec() },
        }
    }
}

#[derive(Debug, Clone)]
pub enum SupervisorAction {
    BoardPassed,
    AskOperator { failed: Vec<usize> },
    RetryOnce { failed: Vec<usize> },
    BoardFailed { failed: Vec<usize> },
}
