//! Coordinated multi-axis step generation (the Master Ticker inner loop).
//!
//! This is the algorithm a fixed-rate timer ISR runs on the MCU: given where the axes
//! are and where the trajectory wants them, decide which axes emit a STEP pulse **this
//! tick**, and in which direction. It is deliberately pure integer logic with no
//! hardware, no floating point, and no allocation, so it is fully testable on the host —
//! the pin and timer wiring is the board's problem, not this module's.
//!
//! ## Why not one PWM timer per axis
//!
//! Independent per-axis PWM generators do not produce coordinated motion: two timers
//! running at a frequency ratio drift in phase, so the tool leaves the straight line
//! between two points. For a placement machine that is not acceptable. Every serious
//! motion controller (Grbl, LinuxCNC, Klipper) therefore runs a single master stepping
//! loop that decides all axes together — which is what this is. It also sidesteps the
//! STM32F407's scarcity of suitable timers (only TIM1/TIM8 carry a repetition counter,
//! far fewer than the machine has axes).
//!
//! ## The rule
//!
//! Hardware can emit at most **one step per axis per tick**. When the trajectory asks
//! for more than that, the axes must fall behind *together*, staying on the commanded
//! line rather than letting the fastest axis race ahead. That is exactly Bresenham: the
//! axis with the largest remaining distance steps every tick, and each other axis steps
//! when its error accumulator crosses that distance, so the emitted step ratio tracks
//! the remaining-distance ratio and the path is preserved.
//!
//! ## What this module does *not* decide
//!
//! It emits **logical** per-axis step/direction, not a GPIO bit pattern: the mapping to
//! ports, pins, and `BSRR` masks depends on the board schematic and belongs to the
//! on-target layer. Nothing here assumes a pin assignment.

use crate::hal::AXES;

/// Which way an axis is being commanded to move.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    /// Increasing step count.
    Positive,
    /// Decreasing step count.
    Negative,
}

impl Direction {
    /// `+1` or `-1`, for arithmetic on step counts.
    #[must_use]
    pub const fn sign(self) -> i32 {
        match self {
            Direction::Positive => 1,
            Direction::Negative => -1,
        }
    }
}

/// What to drive onto the step/direction outputs for one tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StepCommand {
    /// Whether each axis emits a STEP pulse this tick.
    pub step: [bool; AXES],
    /// The DIR level for each axis. Meaningful whenever the corresponding `step` is
    /// true; held from the previous tick otherwise, so DIR is stable before a pulse.
    pub dir: [Direction; AXES],
}

impl StepCommand {
    /// `true` if no axis steps this tick.
    #[must_use]
    pub fn is_idle(&self) -> bool {
        !self.step.iter().any(|s| *s)
    }

    /// How many axes step this tick.
    #[must_use]
    pub fn stepping_axes(&self) -> usize {
        self.step.iter().filter(|s| **s).count()
    }
}

/// The coordinated step generator.
///
/// Holds the commanded step position of each axis — the firmware's own idea of where the
/// axes are, advanced only when a pulse is actually emitted, so it can never drift from
/// the pulses the hardware was told to produce. This is *commanded* position; measured
/// position (where an encoder exists) is a separate fact, compared elsewhere.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StepGen {
    position: [i32; AXES],
    error: [i32; AXES],
    dir: [Direction; AXES],
}

impl StepGen {
    /// A generator starting at a known step position.
    #[must_use]
    pub fn new(position: [i32; AXES]) -> Self {
        StepGen { position, error: [0; AXES], dir: [Direction::Positive; AXES] }
    }

    /// The commanded step position of every axis.
    #[must_use]
    pub fn position(&self) -> [i32; AXES] {
        self.position
    }

    /// Force the commanded position, e.g. after homing establishes a datum. Clears the
    /// Bresenham accumulators, since the previous move's remainder is meaningless once
    /// the reference moves.
    pub fn set_position(&mut self, position: [i32; AXES]) {
        self.position = position;
        self.error = [0; AXES];
    }

    /// Decide this tick's pulses for a given per-axis target.
    ///
    /// At most one step per axis. The axis with the largest remaining distance steps
    /// every tick; the others step in proportion, so the emitted path follows the
    /// straight line to `target` even when the demand exceeds what one tick can deliver.
    pub fn tick(&mut self, target: [i32; AXES]) -> StepCommand {
        let mut remaining = [0_i32; AXES];
        let mut dominant = 0_i32;
        for i in 0..AXES {
            // Saturating: a target at the extreme of i32 must not wrap into the
            // opposite direction, which would drive an axis the wrong way.
            let rem = target
                .get(i)
                .copied()
                .unwrap_or(0)
                .saturating_sub(self.position.get(i).copied().unwrap_or(0));
            if let Some(slot) = remaining.get_mut(i) {
                *slot = rem;
            }
            dominant = dominant.max(rem.saturating_abs());
        }

        let mut cmd = StepCommand { step: [false; AXES], dir: self.dir };
        if dominant == 0 {
            return cmd;
        }

        for i in 0..AXES {
            let rem = remaining.get(i).copied().unwrap_or(0);
            if rem == 0 {
                continue;
            }
            let want = if rem > 0 { Direction::Positive } else { Direction::Negative };
            // A reversal invalidates the accumulated remainder: it was built for the
            // other direction and would otherwise bias the first step back.
            if self.dir.get(i).copied() != Some(want) {
                if let Some(e) = self.error.get_mut(i) {
                    *e = 0;
                }
                if let Some(d) = self.dir.get_mut(i) {
                    *d = want;
                }
            }
            if let Some(d) = cmd.dir.get_mut(i) {
                *d = want;
            }

            let magnitude = rem.saturating_abs();
            let stepping = if magnitude == dominant {
                // The dominant axis steps every tick.
                true
            } else if let Some(e) = self.error.get_mut(i) {
                // Bresenham: accumulate this axis's share and step when it crosses the
                // dominant distance, so the step ratio tracks the distance ratio.
                *e = e.saturating_add(magnitude);
                if *e >= dominant {
                    *e -= dominant;
                    true
                } else {
                    false
                }
            } else {
                // Unreachable for i < AXES; not stepping is the safe answer, and this
                // firmware must never panic to say so.
                false
            };

            if stepping {
                if let Some(s) = cmd.step.get_mut(i) {
                    *s = true;
                }
                if let Some(p) = self.position.get_mut(i) {
                    *p = p.saturating_add(want.sign());
                }
            }
        }
        self.dir = cmd.dir;
        cmd
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run_to(gen: &mut StepGen, target: [i32; AXES], max_ticks: usize) -> usize {
        for t in 0..max_ticks {
            let cmd = gen.tick(target);
            if cmd.is_idle() {
                return t;
            }
        }
        panic!("did not reach {target:?} within {max_ticks} ticks");
    }

    #[test]
    fn never_more_than_one_step_per_axis_per_tick() {
        let mut g = StepGen::new([0; AXES]);
        let target = [1000, 500, 250, 125];
        for _ in 0..2000 {
            let cmd = g.tick(target);
            // The type makes >1 step impossible, but assert the contract explicitly:
            // every stepping axis contributes exactly one pulse.
            assert!(cmd.stepping_axes() <= AXES);
            if cmd.is_idle() {
                break;
            }
        }
        assert_eq!(g.position(), target);
    }

    #[test]
    fn a_diagonal_moves_both_axes_together() {
        // Equal deltas: a true 45° line, both axes step on every tick.
        let mut g = StepGen::new([0; AXES]);
        let target = [100, 100, 0, 0];
        for _ in 0..100 {
            let cmd = g.tick(target);
            assert!(cmd.step[0] && cmd.step[1], "both axes step on a 45 degree line");
        }
        assert_eq!(g.position(), target);
    }

    #[test]
    fn a_two_to_one_move_stays_on_the_straight_line() {
        // The whole point of coordinated stepping: the emitted path must not deviate
        // from the ideal line by more than one step.
        let mut g = StepGen::new([0; AXES]);
        let (dx, dy) = (100_i32, 50_i32);
        let target = [dx, dy, 0, 0];
        for _ in 0..500 {
            let cmd = g.tick(target);
            let p = g.position();
            // Ideal line: y/x == dy/dx  =>  cross product zero. Bound the deviation.
            let deviation = (p[1] as i64 * dx as i64 - p[0] as i64 * dy as i64).abs();
            assert!(
                deviation <= dx as i64,
                "path deviated: pos {p:?} off the {dx}:{dy} line by {deviation}"
            );
            if cmd.is_idle() {
                break;
            }
        }
        assert_eq!(g.position(), target);
    }

    #[test]
    fn negative_and_mixed_directions_are_correct() {
        let mut g = StepGen::new([0; AXES]);
        let target = [-40, 20, -10, 0];
        run_to(&mut g, target, 500);
        assert_eq!(g.position(), target);
    }

    #[test]
    fn a_reversal_does_not_carry_stale_error() {
        let mut g = StepGen::new([0; AXES]);
        run_to(&mut g, [30, 7, 0, 0], 200);
        // Reverse: the accumulator from the outbound leg must not bias the return.
        let back = [0, 0, 0, 0];
        run_to(&mut g, back, 200);
        assert_eq!(g.position(), back);
    }

    #[test]
    fn a_zero_move_emits_nothing() {
        let mut g = StepGen::new([5, 5, 5, 5]);
        let cmd = g.tick([5, 5, 5, 5]);
        assert!(cmd.is_idle());
        assert_eq!(g.position(), [5, 5, 5, 5]);
    }

    #[test]
    fn tracks_a_moving_setpoint_one_step_at_a_time() {
        // The normal case: the trajectory advances the setpoint slowly, so the generator
        // simply follows it, one step per tick, with at most one step of lag.
        let mut g = StepGen::new([0; AXES]);
        for k in 1..=50 {
            let cmd = g.tick([k, 0, 0, 0]);
            assert!(cmd.step[0], "follows the advancing setpoint");
            assert_eq!(g.position()[0], k);
        }
    }

    #[test]
    fn dominant_axis_reaches_target_without_overshoot() {
        let mut g = StepGen::new([0; AXES]);
        let target = [17, 0, 0, 0];
        run_to(&mut g, target, 100);
        assert_eq!(g.position(), target, "stops exactly on target, never past it");
        // Further ticks do nothing.
        assert!(g.tick(target).is_idle());
    }
}
