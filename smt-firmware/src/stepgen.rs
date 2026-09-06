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
//! ## Two groups, two algorithms
//!
//! Machine inspection (`docs/HARDWARE-FINDINGS.md`) shows the axes fall into two groups
//! that must **not** share one Bresenham loop:
//!
//! * **Gantry** (X, Y) — a vector move in the plane. These must stay on the commanded
//!   straight line, so they are generated together by [`CoordinatedStepGen`].
//! * **Head Z** (one per nozzle) — independent plunge/retract at each stop. These are
//!   *not* on a shared line with anything, so they use [`IndependentStepGen`]. Putting
//!   them in a coordinated group would be a bug: the dominant-axis rule would couple
//!   them, and one head travelling far would force another to descend proportionally
//!   slower.
//!
//! [`MotionGroups`] owns one of each.
//!
//! ## ⚠ Y1/Y2 and gantry racking
//!
//! The gantry's Y is driven by **two** servos. If they ever receive different step
//! counts the gantry twists (racking), the linear guides bind, and the belt or ballscrew
//! fails. That is made **unrepresentable** here rather than merely checked: the generator
//! has a single logical [`GantryAxis::Y`], and the board layer drives both Y1 and Y2 pins
//! from that one axis in the same register write. There is no way to express "step Y1
//! only".
//!
//! This prevents *commanding* racking. It does **not** detect racking that happens
//! anyway — a drive faulting, losing steps, or binding mechanically. Both Y servos carry
//! encoders, so a runtime comparison of Y1 against Y2 feedback, tripping a fault beyond a
//! threshold, is still required. That is not implemented here because it is not yet known
//! whether both encoders are wired back to the MCU.
//!
//! ## What this module does *not* decide
//!
//! It emits **logical** per-axis step/direction, not a GPIO bit pattern: the mapping to
//! ports, pins, and `BSRR` masks depends on the board schematic and belongs to the
//! on-target layer. Nothing here assumes a pin assignment.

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

/// What to drive onto the step/direction outputs of one group for one tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StepCommand<const N: usize> {
    /// Whether each axis emits a STEP pulse this tick.
    pub step: [bool; N],
    /// The DIR level for each axis. Meaningful whenever the corresponding `step` is
    /// true; held from the previous tick otherwise, so DIR is stable before a pulse.
    pub dir: [Direction; N],
}

impl<const N: usize> StepCommand<N> {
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

/// A **coordinated** step generator: the axes in it stay on the commanded straight line.
///
/// Use this for axes that describe one vector move together — the gantry. Do **not** put
/// mutually independent axes in one of these: the dominant-axis rule would couple them.
///
/// Holds the commanded step position of each axis — the firmware's own idea of where the
/// axes are, advanced only when a pulse is actually emitted, so it can never drift from
/// the pulses the hardware was told to produce. This is *commanded* position; measured
/// position (where an encoder exists) is a separate fact, compared elsewhere.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoordinatedStepGen<const N: usize> {
    position: [i32; N],
    error: [i32; N],
    dir: [Direction; N],
}

impl<const N: usize> CoordinatedStepGen<N> {
    /// A generator starting at a known step position.
    #[must_use]
    pub fn new(position: [i32; N]) -> Self {
        CoordinatedStepGen { position, error: [0; N], dir: [Direction::Positive; N] }
    }

    /// The commanded step position of every axis.
    #[must_use]
    pub fn position(&self) -> [i32; N] {
        self.position
    }

    /// Force the commanded position, e.g. after homing establishes a datum. Clears the
    /// Bresenham accumulators, since the previous move's remainder is meaningless once
    /// the reference moves.
    pub fn set_position(&mut self, position: [i32; N]) {
        self.position = position;
        self.error = [0; N];
    }

    /// Decide this tick's pulses for a given per-axis target.
    ///
    /// At most one step per axis. The axis with the largest remaining distance steps
    /// every tick; the others step in proportion, so the emitted path follows the
    /// straight line to `target` even when the demand exceeds what one tick can deliver.
    pub fn tick(&mut self, target: [i32; N]) -> StepCommand<N> {
        let mut remaining = [0_i32; N];
        let mut dominant = 0_i32;
        for i in 0..N {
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

        let mut cmd = StepCommand { step: [false; N], dir: self.dir };
        if dominant == 0 {
            return cmd;
        }

        for i in 0..N {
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
                // Unreachable for i < N; not stepping is the safe answer, and this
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

/// An **independent** step generator: each axis chases its own target on its own.
///
/// Use this for axes that share no common path — the per-head nozzle Z axes. Each axis
/// emits at most one step per tick toward its target, and the axes do not influence each
/// other. Because the host's trajectory already shapes each axis's velocity, following
/// the setpoint one step at a time reproduces the commanded profile, including a soft
/// landing on a fragile package.
///
/// Putting these axes in a [`CoordinatedStepGen`] instead would be a bug: the
/// dominant-axis rule would slow one head's descent in proportion to another's travel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndependentStepGen<const N: usize> {
    position: [i32; N],
    dir: [Direction; N],
}

impl<const N: usize> IndependentStepGen<N> {
    /// A generator starting at a known step position.
    #[must_use]
    pub fn new(position: [i32; N]) -> Self {
        IndependentStepGen { position, dir: [Direction::Positive; N] }
    }

    /// The commanded step position of every axis.
    #[must_use]
    pub fn position(&self) -> [i32; N] {
        self.position
    }

    /// Force the commanded position, e.g. after a head homes on its limit sensor.
    pub fn set_position(&mut self, position: [i32; N]) {
        self.position = position;
    }

    /// Step every axis that still has distance to cover, one step each, independently.
    pub fn tick(&mut self, target: [i32; N]) -> StepCommand<N> {
        let mut cmd = StepCommand { step: [false; N], dir: self.dir };
        for i in 0..N {
            let pos = self.position.get(i).copied().unwrap_or(0);
            let rem = target.get(i).copied().unwrap_or(0).saturating_sub(pos);
            if rem == 0 {
                continue;
            }
            let want = if rem > 0 { Direction::Positive } else { Direction::Negative };
            if let Some(d) = cmd.dir.get_mut(i) {
                *d = want;
            }
            if let Some(sl) = cmd.step.get_mut(i) {
                *sl = true;
            }
            if let Some(p) = self.position.get_mut(i) {
                *p = p.saturating_add(want.sign());
            }
        }
        self.dir = cmd.dir;
        cmd
    }
}

/// The gantry's logical axes.
///
/// # ⚠ There is deliberately no `Y1`/`Y2`
///
/// The gantry's Y is driven by two servos that must receive **identical** step trains, or
/// the gantry racks and the mechanism is damaged. Exposing them as two axes would make
/// "step Y1 only" a representable — and therefore eventually reachable — state. Instead
/// there is one [`GantryAxis::Y`], and the board layer asserts both Y1 and Y2 step pins
/// from it in the same register write. Racking-by-command is thus impossible to express.
///
/// This also makes the open hardware question harmless: whether Y2 is slaved inside the
/// servo drive or needs its own pin is now purely a board-layer detail, not an
/// architectural one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GantryAxis {
    /// Gantry X.
    X,
    /// Gantry Y — drives **both** Y servos indivisibly.
    Y,
}

impl GantryAxis {
    /// Index into a gantry step vector.
    #[must_use]
    pub const fn index(self) -> usize {
        match self {
            GantryAxis::X => 0,
            GantryAxis::Y => 1,
        }
    }
}

/// The number of gantry axes: X and the one logical (dual-servo) Y.
pub const GANTRY_AXES: usize = 2;

/// The machine's step generators, split into the groups that must not share a loop.
///
/// `HEADS` is the number of nozzle Z axes. The board carries `Z1..Z12` connectors with
/// eight currently populated, so this is a const parameter rather than a fixed number.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MotionGroups<const HEADS: usize> {
    /// The gantry, generated as one coordinated vector move.
    pub gantry: CoordinatedStepGen<GANTRY_AXES>,
    /// The per-head nozzle Z axes, generated independently of each other.
    pub heads: IndependentStepGen<HEADS>,
}

impl<const HEADS: usize> MotionGroups<HEADS> {
    /// Groups starting at known positions.
    #[must_use]
    pub fn new(gantry: [i32; GANTRY_AXES], heads: [i32; HEADS]) -> Self {
        MotionGroups {
            gantry: CoordinatedStepGen::new(gantry),
            heads: IndependentStepGen::new(heads),
        }
    }

    /// Advance both groups one tick. They are stepped in the same tick but computed
    /// independently, which is exactly the intent: the gantry holds its line while each
    /// head plunges on its own schedule.
    pub fn tick(
        &mut self,
        gantry_target: [i32; GANTRY_AXES],
        head_targets: [i32; HEADS],
    ) -> (StepCommand<GANTRY_AXES>, StepCommand<HEADS>) {
        (self.gantry.tick(gantry_target), self.heads.tick(head_targets))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const AXES: usize = 4;

    fn run_to(gen: &mut CoordinatedStepGen<AXES>, target: [i32; AXES], max_ticks: usize) -> usize {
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
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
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
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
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
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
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
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
        let target = [-40, 20, -10, 0];
        run_to(&mut g, target, 500);
        assert_eq!(g.position(), target);
    }

    #[test]
    fn a_reversal_does_not_carry_stale_error() {
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
        run_to(&mut g, [30, 7, 0, 0], 200);
        // Reverse: the accumulator from the outbound leg must not bias the return.
        let back = [0, 0, 0, 0];
        run_to(&mut g, back, 200);
        assert_eq!(g.position(), back);
    }

    #[test]
    fn a_zero_move_emits_nothing() {
        let mut g = CoordinatedStepGen::<AXES>::new([5, 5, 5, 5]);
        let cmd = g.tick([5, 5, 5, 5]);
        assert!(cmd.is_idle());
        assert_eq!(g.position(), [5, 5, 5, 5]);
    }

    #[test]
    fn tracks_a_moving_setpoint_one_step_at_a_time() {
        // The normal case: the trajectory advances the setpoint slowly, so the generator
        // simply follows it, one step per tick, with at most one step of lag.
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
        for k in 1..=50 {
            let cmd = g.tick([k, 0, 0, 0]);
            assert!(cmd.step[0], "follows the advancing setpoint");
            assert_eq!(g.position()[0], k);
        }
    }

    #[test]
    fn independent_axes_do_not_slow_each_other() {
        // THE BUG THIS GROUPING EXISTS TO PREVENT. Head 0 must descend 4 steps while
        // head 1 travels 100. Under a coordinated (Bresenham) generator head 0 would be
        // dragged out over head 1's whole move; independently it finishes in 4 ticks.
        let mut indep = IndependentStepGen::<2>::new([0, 0]);
        for _ in 0..4 {
            let cmd = indep.tick([4, 100]);
            assert!(cmd.step[0], "head 0 descends at full rate, uncoupled from head 1");
        }
        assert_eq!(indep.position()[0], 4, "head 0 arrives in 4 ticks");

        // Contrast: the coordinated generator deliberately couples them, which is right
        // for a gantry vector and wrong for independent heads.
        let mut coord = CoordinatedStepGen::<2>::new([0, 0]);
        for _ in 0..4 {
            coord.tick([4, 100]);
        }
        assert!(
            coord.position()[0] < 4,
            "coordinated generator holds axis 0 back to stay on the line: {:?}",
            coord.position()
        );
    }

    #[test]
    fn independent_generator_reaches_every_target() {
        let mut g = IndependentStepGen::<4>::new([0; 4]);
        let target = [10, -7, 3, 0];
        for _ in 0..50 {
            if g.tick(target).is_idle() {
                break;
            }
        }
        assert_eq!(g.position(), target);
    }

    #[test]
    fn gantry_y_is_a_single_logical_axis() {
        // There is no Y1/Y2 to desynchronise: the gantry vector has exactly two slots,
        // so "step Y1 but not Y2" cannot be expressed at all.
        assert_eq!(GANTRY_AXES, 2);
        assert_eq!(GantryAxis::X.index(), 0);
        assert_eq!(GantryAxis::Y.index(), 1);

        let mut g = CoordinatedStepGen::<GANTRY_AXES>::new([0, 0]);
        let cmd = g.tick([10, 10]);
        assert!(cmd.step[GantryAxis::Y.index()], "the single Y axis steps");
        assert_eq!(cmd.step.len(), 2, "no third slot exists for a second Y");
    }

    #[test]
    fn motion_groups_step_gantry_and_heads_in_the_same_tick() {
        let mut m = MotionGroups::<8>::new([0, 0], [0; 8]);
        let mut heads = [0_i32; 8];
        heads[3] = 5;
        let (gantry_cmd, head_cmd) = m.tick([50, 50], heads);
        assert!(gantry_cmd.step[0] && gantry_cmd.step[1], "gantry moves on its line");
        assert!(head_cmd.step[3], "head 3 plunges in the same tick");
        assert!(!head_cmd.step[0], "an idle head emits nothing");
    }

    #[test]
    fn a_head_plunge_does_not_disturb_the_gantry_line() {
        // The gantry must hold its 2:1 line regardless of what the heads are doing.
        let mut m = MotionGroups::<8>::new([0, 0], [0; 8]);
        let mut heads = [0_i32; 8];
        heads[0] = 200; // a long, slow head move running concurrently
        for _ in 0..100 {
            m.tick([100, 50], heads);
            let p = m.gantry.position();
            let deviation = (p[1] as i64 * 100 - p[0] as i64 * 50).abs();
            assert!(deviation <= 100, "gantry left its line: {p:?}");
        }
    }

    #[test]
    fn dominant_axis_reaches_target_without_overshoot() {
        let mut g = CoordinatedStepGen::<AXES>::new([0; AXES]);
        let target = [17, 0, 0, 0];
        run_to(&mut g, target, 100);
        assert_eq!(g.position(), target, "stops exactly on target, never past it");
        // Further ticks do nothing.
        assert!(g.tick(target).is_idle());
    }
}
