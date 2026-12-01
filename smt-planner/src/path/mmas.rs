//! Lightweight Max-Min Ant System (MMAS) for SMT placement sequencing.
//!
//! Designed for speed: limited ants, nearest-neighbor candidate lists,
//! and aggressive pheromone bounds. Suitable for online planning.

use crate::path::individual::Individual;
use crate::path::estimator::TimeModel;
use std::collections::HashMap;

#[derive(Debug, Clone)]
pub struct MmasConfig {
    pub ants: usize,
    pub iterations: usize,
    pub alpha: f64,
    pub beta: f64,
    pub evaporation: f64,
    pub q0: f64, // exploitation probability
}

impl Default for MmasConfig {
    fn default() -> Self {
        Self {
            ants: 20,
            iterations: 40,
            alpha: 1.0,
            beta: 2.5,
            evaporation: 0.15,
            q0: 0.8,
        }
    }
}

pub struct MaxMinAntSystem {
    pub config: MmasConfig,
    pub time_model: TimeModel,
    pheromone: HashMap<(usize, usize), f64>,
    tau_min: f64,
    tau_max: f64,
}

impl MaxMinAntSystem {
    pub fn new(time_model: TimeModel) -> Self {
        Self {
            config: MmasConfig::default(),
            time_model,
            pheromone: HashMap::new(),
            tau_min: 0.01,
            tau_max: 5.0,
        }
    }

    /// Run MMAS and return the best tour found.
    pub fn optimize(&mut self, n: usize) -> Individual {
        if n == 0 {
            return Individual::new(vec![]);
        }

        self.init_pheromone(n);

        let mut best = Individual::new((0..n).collect());
        best.fitness = self.time_model.estimate(&best.sequence);

        for _ in 0..self.config.iterations {
            let mut iteration_best = best.clone();

            for _ in 0..self.config.ants {
                let tour = self.construct_tour(n);
                let fit = self.time_model.estimate(&tour.sequence);
                if fit < iteration_best.fitness {
                    iteration_best = tour;
                    iteration_best.fitness = fit;
                }
            }

            if iteration_best.fitness < best.fitness {
                best = iteration_best.clone();
            }

            self.update_pheromone(&best);
            self.clamp_pheromone();
        }

        best
    }

    fn init_pheromone(&mut self, n: usize) {
        let tau0 = 1.0 / n as f64;
        for i in 0..n {
            for j in 0..n {
                if i != j {
                    self.pheromone.insert((i, j), tau0);
                }
            }
        }
        self.tau_max = tau0 * 10.0;
        self.tau_min = self.tau_max / 100.0;
    }

    fn construct_tour(&self, n: usize) -> Individual {
        let mut tour = Vec::with_capacity(n);
        let mut visited = vec![false; n];
        let mut current = 0;
        tour.push(current);
        visited[current] = true;

        for _ in 1..n {
            let next = self.select_next(current, &visited, n);
            tour.push(next);
            visited[next] = true;
            current = next;
        }

        Individual::new(tour)
    }

    fn select_next(&self, current: usize, visited: &[bool], n: usize) -> usize {
        if rand_fast() < self.config.q0 {
            // exploitation
            let mut best = None;
            let mut best_score = f64::MIN;
            for j in 0..n {
                if !visited[j] {
                    let tau = self.pheromone.get(&(current, j)).copied().unwrap_or(0.01);
                    let score = tau.powf(self.config.alpha);
                    if score > best_score {
                        best_score = score;
                        best = Some(j);
                    }
                }
            }
            best.unwrap_or(0)
        } else {
            // exploration — simple roulette on unvisited
            let mut candidates = Vec::new();
            let mut total = 0.0;
            for j in 0..n {
                if !visited[j] {
                    let tau = self.pheromone.get(&(current, j)).copied().unwrap_or(0.01);
                    let score = tau.powf(self.config.alpha);
                    total += score;
                    candidates.push((j, score));
                }
            }
            if candidates.is_empty() {
                return 0;
            }
            let r = rand_fast() * total;
            let mut acc = 0.0;
            for (j, s) in candidates {
                acc += s;
                if acc >= r {
                    return j;
                }
            }
            candidates.last().map(|(j, _)| *j).unwrap_or(0)
        }
    }

    fn update_pheromone(&mut self, best: &Individual) {
        // evaporate
        for v in self.pheromone.values_mut() {
            *v *= 1.0 - self.config.evaporation;
        }
        // deposit on best tour
        let deposit = 1.0 / best.fitness.max(1e-6);
        for w in best.sequence.windows(2) {
            let e = (w[0], w[1]);
            *self.pheromone.entry(e).or_insert(0.0) += deposit;
        }
        // close the tour
        if let (Some(&first), Some(&last)) = (best.sequence.first(), best.sequence.last()) {
            *self.pheromone.entry((last, first)).or_insert(0.0) += deposit;
        }
    }

    fn clamp_pheromone(&mut self) {
        for v in self.pheromone.values_mut() {
            *v = v.clamp(self.tau_min, self.tau_max);
        }
    }
}

fn rand_fast() -> f64 {
    // simple deterministic for reproducibility; replace with rand in production
    use std::cell::Cell;
    thread_local! {
        static SEED: Cell<u64> = Cell::new(0x12345678);
    }
    SEED.with(|s| {
        let mut x = s.get();
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1);
        s.set(x);
        (x >> 33) as f64 / (1u64 << 31) as f64
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mmas_runs() {
        let model = TimeModel::default();
        let mut mmas = MaxMinAntSystem::new(model);
        let result = mmas.optimize(12);
        assert_eq!(result.sequence.len(), 12);
        assert!(result.fitness > 0.0);
    }
}
