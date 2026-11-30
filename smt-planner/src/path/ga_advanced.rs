//! نسخه پیشرفته Genetic Algorithm
//! با Crossover واقعی (OX) و پذیرش Simulated Annealing

use crate::path::individual::Individual;
use crate::path::estimator::TimeModel;

#[derive(Debug, Clone)]
pub struct AdvancedGaConfig {
    pub population_size: usize,
    pub generations: usize,
    pub crossover_rate: f64,
    pub mutation_rate: f64,
    pub elite_count: usize,
    pub initial_temperature: f64,
    pub cooling_rate: f64,
}

impl Default for AdvancedGaConfig {
    fn default() -> Self {
        Self {
            population_size: 60,
            generations: 50,
            crossover_rate: 0.85,
            mutation_rate: 0.12,
            elite_count: 5,
            initial_temperature: 100.0,
            cooling_rate: 0.95,
        }
    }
}

pub struct AdvancedGeneticAlgorithm {
    pub config: AdvancedGaConfig,
    pub time_model: TimeModel,
}

impl AdvancedGeneticAlgorithm {
    pub fn new(time_model: TimeModel) -> Self {
        Self {
            config: AdvancedGaConfig::default(),
            time_model,
        }
    }

    /// اجرای GA پیشرفته
    pub fn run(&self, n: usize, seed: Option<Individual>) -> Individual {
        let mut population = self.init_population(n, seed);
        let mut temperature = self.config.initial_temperature;

        for gen in 0..self.config.generations {
            self.evaluate(&mut population);

            population.sort_by(|a, b| a.fitness.partial_cmp(&b.fitness).unwrap_or(std::cmp::Ordering::Equal));

            let mut next_gen = population[..self.config.elite_count].to_vec();

            while next_gen.len() < self.config.population_size {
                let p1 = self.tournament_select(&population);
                let p2 = self.tournament_select(&population);

                let mut child = if self.rand() < self.config.crossover_rate {
                    self.order_crossover(&p1, &p2)
                } else {
                    p1.clone()
                };

                if self.rand() < self.config.mutation_rate {
                    self.mutate(&mut child);
                }

                // پذیرش SA
                let child_fit = self.time_model.estimate(&child.sequence);
                let parent_fit = p1.fitness;
                if self.accept_sa(parent_fit, child_fit, temperature) {
                    child.fitness = child_fit;
                    next_gen.push(child);
                } else {
                    next_gen.push(p1.clone());
                }
            }

            population = next_gen;
            temperature *= self.config.cooling_rate;

            if gen % 10 == 0 {
                // می‌توان لاگ کرد
            }
        }

        self.evaluate(&mut population);
        population.into_iter()
            .min_by(|a, b| a.fitness.partial_cmp(&b.fitness).unwrap_or(std::cmp::Ordering::Equal))
            .unwrap_or_else(|| Individual::new(vec![]))
    }

    fn init_population(&self, n: usize, seed: Option<Individual>) -> Vec<Individual> {
        let mut pop = Vec::with_capacity(self.config.population_size);
        if let Some(s) = seed {
            pop.push(s);
        }
        while pop.len() < self.config.population_size {
            pop.push(Individual::random(n));
        }
        pop
    }

    fn evaluate(&self, population: &mut [Individual]) {
        for ind in population.iter_mut() {
            ind.fitness = self.time_model.estimate(&ind.sequence);
        }
    }

    /// Order Crossover (OX) — مناسب برای مسائل جایگشتی
    fn order_crossover(&self, p1: &Individual, p2: &Individual) -> Individual {
        let n = p1.sequence.len();
        if n < 2 {
            return p1.clone();
        }
        let start = (self.rand() * n as f64) as usize % n;
        let end = start + (self.rand() * (n - start) as f64) as usize;

        let mut child_seq = vec![usize::MAX; n];
        // کپی بخش از والد اول
        for i in start..end.min(n) {
            child_seq[i] = p1.sequence[i];
        }

        // پر کردن بقیه از والد دوم
        let mut pos = end % n;
        for &gene in &p2.sequence {
            if !child_seq.contains(&gene) {
                while child_seq[pos] != usize::MAX {
                    pos = (pos + 1) % n;
                }
                child_seq[pos] = gene;
            }
        }

        Individual::new(child_seq)
    }

    fn mutate(&self, ind: &mut Individual) {
        let n = ind.sequence.len();
        if n > 1 {
            let i = (self.rand() * n as f64) as usize % n;
            let j = (self.rand() * n as f64) as usize % n;
            ind.sequence.swap(i, j);
        }
    }

    fn tournament_select<'a>(&self, pop: &'a [Individual]) -> &'a Individual {
        let a = (self.rand() * pop.len() as f64) as usize % pop.len();
        let b = (self.rand() * pop.len() as f64) as usize % pop.len();
        if pop[a].fitness < pop[b].fitness { &pop[a] } else { &pop[b] }
    }

    fn accept_sa(&self, current: f64, candidate: f64, temp: f64) -> bool {
        if candidate < current {
            true
        } else {
            let delta = candidate - current;
            self.rand() < (-delta / temp.max(0.01)).exp()
        }
    }

    fn rand(&self) -> f64 {
        // در تولید از rand::random استفاده کنید
        0.42
    }
}
