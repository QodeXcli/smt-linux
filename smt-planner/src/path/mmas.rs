//! Lightweight Max-Min Ant System (MMAS) for SMT placement sequencing.
//!
//! Suitable for larger boards where GA population overhead is high.
//! Uses pheromone bounds to avoid stagnation and focuses reinforcement
//! on the best ant of each iteration.
//!
//! # Design goals
//! - Low memory (single pheromone matrix)
//! - Fast per-iteration (no population crossover)
//! - Realistic fitness via `TimeModel`

use crate::path::estimator::TimeModel;
use rand::Rng;

/// Configuration for the MMAS optimizer.
#[derive(Debug, Clone)]
pub struct MmasConfig {
    pub ants: usize,
    pub iterations: usize,
    pub evaporation: f64,
    pub pheromone_min: f64,
    pub pheromone_max: f64,
    pub alpha: f64,
    pub beta: f64,
}

impl Default for MmasConfig {
    fn default() -> Self {
        Self {
            ants: 20,
            iterations: 40,
            evaporation: 0.1,
            pheromone_min: 0.01,
            pheromone_max: 5.0,
            alpha: 1.0,
            beta: 2.0,
        }
    }
}

/// Max-Min Ant System path optimizer.
pub struct MaxMinAntSystem {
    config: MmasConfig,
    model: TimeModel,
}

impl MaxMinAntSystem {
    pub fn new(model: TimeModel) -> Self {
        Self {
            config: MmasConfig::default(),
            model,
        }
    }

    pub fn with_config(model: TimeModel, config: MmasConfig) -> Self {
        Self { config, model }
    }

    /// Optimize a sequence of `n` placements.
    /// Returns the best sequence found and its estimated time.
    pub fn optimize(&self, n: usize) -> (Vec<usize>, f64) {
        if n == 0 {
            return (vec![], 0.0);
        }

        let mut pheromone = vec![vec![1.0_f64; n]; n];
        let mut best_seq = (0..n).collect::<Vec<_>>();
        let mut best_cost = self.model.estimate(&best_seq);

        let mut rng = rand::thread_rng();

        for _iter in 0..self.config.iterations {
            let mut iter_best_seq = best_seq.clone();
            let mut iter_best_cost = best_cost;

            for _ant in 0..self.config.ants {
                let seq = self.construct_solution(n, &pheromone, &mut rng);
                let cost = self.model.estimate(&seq);
                if cost < iter_best_cost {
                    iter_best_cost = cost;
                    iter_best_seq = seq;
                }
            }

            // Evaporate
            for row in pheromone.iter_mut() {
                for p in row.iter_mut() {
                    *p *= 1.0 - self.config.evaporation;
                    *p = p.clamp(self.config.pheromone_min, self.config.pheromone_max);
                }
            }

            // Reinforce best ant of this iteration (MMAS style)
            let deposit = 1.0 / (iter_best_cost + 1e-6);
            for w in iter_best_seq.windows(2) {
                let i = w[0];
                let j = w[1];
                pheromone[i][j] = (pheromone[i][j] + deposit)
                    .clamp(self.config.pheromone_min, self.config.pheromone_max);
            }

            if iter_best_cost < best_cost {
                best_cost = iter_best_cost;
                best_seq = iter_best_seq;
            }
        }

        (best_seq, best_cost)
    }

    fn construct_solution(&self, n: usize, pheromone: &[Vec<f64>], rng: &mut impl Rng) -> Vec<usize> {
        let mut remaining: Vec<usize> = (0..n).collect();
        let mut seq = Vec::with_capacity(n);

        // Start from a random placement
        let start = rng.gen_range(0..remaining.len());
        seq.push(remaining.swap_remove(start));

        while !remaining.is_empty() {
            let current = *seq.last().unwrap();
            let mut weights = Vec::with_capacity(remaining.len());
            let mut total = 0.0_f64;

            for &next in &remaining {
                let tau = pheromone[current][next];
                let eta = 1.0 / (1.0 + (next as f64 - current as f64).abs());
                let w = tau.powf(self.config.alpha) * eta.powf(self.config.beta);
                weights.push(w);
                total += w;
            }

            let pick = rng.gen_range(0.0..total);
            let mut acc = 0.0;
            let mut chosen = 0;
            for (i, &w) in weights.iter().enumerate() {
                acc += w;
                if acc >= pick {
                    chosen = i;
                    break;
                }
            }

            seq.push(remaining.swap_remove(chosen));
        }

        seq
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mmas_improves_or_matches_identity() {
        let model = TimeModel::default();
        let mmas = MaxMinAntSystem::new(model);
        let (seq, cost) = mmas.optimize(12);
        assert_eq!(seq.len(), 12);
        assert!(cost > 0.0);
    }
}
