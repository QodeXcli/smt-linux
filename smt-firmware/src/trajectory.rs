//! Streamed trajectory buffer — the Grbl / LinuxCNC pattern `CLAUDE.md` mandates.
//!
//! The host cannot command motion every control tick: at 115200 baud a command/response
//! pair costs over a millisecond, while the axis loop wants to run far faster than that
//! (see `smt_protocol`'s framing arithmetic). So the host streams **checkpoints ahead of
//! time** — "be at these step positions at tick T" — into this buffer, and the firmware
//! interpolates between them locally every control tick. The link rate becomes a
//! *refill* rate, not a servo rate.
//!
//! # ⚠ Underrun is a stop condition, not a glitch
//!
//! If the buffer empties — the host fell behind, or the link died — the firmware must
//! **hold position**, never extrapolate past the last checkpoint. Extrapolating guesses
//! where the host wanted the gantry to go and is exactly how a stalled link turns into a
//! runaway that nothing stops automatically — the E-stop works, but it needs a person to
//! reach it. [`Trajectory::setpoint`] reports an [`Interp::Underrun`] the moment `now`
//! passes the last checkpoint, and the control loop treats that as a fault.

use crate::hal::AXES;

/// A single streamed checkpoint: where every axis should be at a given tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Checkpoint {
    /// The monotonic tick at which the axes should reach `steps`.
    pub at_tick: u64,
    /// Target step position per axis, indexed as [`crate::hal::axis_index`].
    pub steps: [i32; AXES],
}

/// The result of asking the trajectory for a setpoint at a given tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Interp {
    /// No checkpoints at all: nothing to do, hold wherever we are.
    Idle,
    /// Interpolated setpoint between two checkpoints (or exactly on one).
    Setpoint {
        /// Per-axis step setpoint for this tick.
        steps: [i32; AXES],
    },
    /// `now` is past the last checkpoint and the buffer was not refilled. Hold the last
    /// known position and raise a fault.
    Underrun {
        /// The last checkpoint's positions, to hold at.
        hold: [i32; AXES],
    },
}

/// A fixed-capacity ring of checkpoints. No allocation — `CAP` is chosen at the call
/// site to fit the MCU's RAM budget.
#[derive(Debug, Clone)]
pub struct Trajectory<const CAP: usize> {
    ring: [Checkpoint; CAP],
    head: usize,
    len: usize,
    last_popped: Option<Checkpoint>,
}

/// Why a checkpoint was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushError {
    /// The buffer is full; the host is streaming faster than the firmware consumes.
    Full,
    /// The checkpoint's tick is not strictly after the last one queued. Time must move
    /// forward, or interpolation is undefined.
    NotMonotonic {
        /// The rejected tick.
        got: u64,
        /// The last tick already queued.
        last: u64,
    },
}

impl<const CAP: usize> Default for Trajectory<CAP> {
    fn default() -> Self {
        Trajectory::new()
    }
}

impl<const CAP: usize> Trajectory<CAP> {
    /// An empty trajectory.
    #[must_use]
    pub fn new() -> Self {
        Trajectory {
            ring: [Checkpoint { at_tick: 0, steps: [0; AXES] }; CAP],
            head: 0,
            len: 0,
            last_popped: None,
        }
    }

    /// How many checkpoints are queued.
    #[must_use]
    pub fn len(&self) -> usize {
        self.len
    }

    /// Whether the buffer is empty.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Whether the buffer is full.
    #[must_use]
    pub fn is_full(&self) -> bool {
        self.len == CAP
    }

    /// The tick of the newest queued checkpoint, if any.
    #[must_use]
    fn newest_tick(&self) -> Option<u64> {
        if self.len == 0 {
            return None;
        }
        let idx = (self.head + self.len - 1) % CAP;
        self.ring.get(idx).map(|c| c.at_tick)
    }

    fn get(&self, offset: usize) -> Option<Checkpoint> {
        if offset >= self.len {
            return None;
        }
        self.ring.get((self.head + offset) % CAP).copied()
    }

    /// Queue a checkpoint from the host.
    ///
    /// # Errors
    /// [`PushError::Full`] if there is no room, or [`PushError::NotMonotonic`] if its
    /// tick does not strictly exceed the newest queued tick.
    pub fn push(&mut self, checkpoint: Checkpoint) -> Result<(), PushError> {
        if let Some(last) = self.newest_tick() {
            if checkpoint.at_tick <= last {
                return Err(PushError::NotMonotonic { got: checkpoint.at_tick, last });
            }
        } else if let Some(prev) = self.last_popped {
            // Even across a drained buffer, time must keep moving forward.
            if checkpoint.at_tick <= prev.at_tick {
                return Err(PushError::NotMonotonic {
                    got: checkpoint.at_tick,
                    last: prev.at_tick,
                });
            }
        }
        if self.is_full() {
            return Err(PushError::Full);
        }
        let idx = (self.head + self.len) % CAP;
        if let Some(slot) = self.ring.get_mut(idx) {
            *slot = checkpoint;
            self.len += 1;
        }
        Ok(())
    }

    /// Discard checkpoints entirely in the past relative to `now`, keeping the one the
    /// current segment starts from. Called each tick before [`Trajectory::setpoint`].
    pub fn advance_to(&mut self, now: u64) {
        // Pop while there are at least two checkpoints and the second is still <= now,
        // so the segment [first, second] always straddles `now` where possible.
        while self.len >= 2 {
            let second = match self.get(1) {
                Some(c) => c,
                None => break,
            };
            if second.at_tick <= now {
                self.last_popped = self.get(0);
                self.head = (self.head + 1) % CAP;
                self.len -= 1;
            } else {
                break;
            }
        }
    }

    /// The interpolated setpoint at `now`.
    ///
    /// Call [`Trajectory::advance_to`] first. Linear interpolation in step space between
    /// the two surrounding checkpoints; holds on a single checkpoint; reports
    /// [`Interp::Underrun`] once `now` passes the last checkpoint.
    #[must_use]
    pub fn setpoint(&self, now: u64) -> Interp {
        let Some(first) = self.get(0) else {
            // Nothing queued. If we ever ran, hold the last position; else idle.
            return match self.last_popped {
                Some(last) => Interp::Underrun { hold: last.steps },
                None => Interp::Idle,
            };
        };

        let Some(second) = self.get(1) else {
            // One checkpoint. Before its tick, hold `first`; at/after it, that is the end
            // of the known trajectory — underrun unless the host refills.
            if now < first.at_tick {
                return Interp::Setpoint { steps: first.steps };
            }
            return Interp::Underrun { hold: first.steps };
        };

        if now <= first.at_tick {
            return Interp::Setpoint { steps: first.steps };
        }
        if now >= second.at_tick {
            // advance_to should have popped this; if not, we are exactly on `second`.
            return Interp::Setpoint { steps: second.steps };
        }

        // Linear interpolation in i64 to avoid overflow, then back to i32.
        let span = second.at_tick.saturating_sub(first.at_tick).max(1);
        let elapsed = now.saturating_sub(first.at_tick);
        let mut steps = [0i32; AXES];
        for (i, slot) in steps.iter_mut().enumerate() {
            let a = i64::from(first.steps.get(i).copied().unwrap_or(0));
            let b = i64::from(second.steps.get(i).copied().unwrap_or(0));
            let delta = b - a;
            let interp = a + delta.saturating_mul(elapsed as i64) / span as i64;
            *slot = i32::try_from(interp).unwrap_or(if interp < 0 { i32::MIN } else { i32::MAX });
        }
        Interp::Setpoint { steps }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cp(at: u64, x: i32) -> Checkpoint {
        Checkpoint { at_tick: at, steps: [x, 0, 0, 0] }
    }

    #[test]
    fn an_empty_trajectory_is_idle() {
        let t = Trajectory::<8>::new();
        assert_eq!(t.setpoint(100), Interp::Idle);
    }

    #[test]
    fn it_interpolates_linearly_between_two_checkpoints() {
        let mut t = Trajectory::<8>::new();
        t.push(cp(100, 0)).expect("push");
        t.push(cp(200, 1000)).expect("push");
        t.advance_to(150);
        // Halfway in time -> halfway in steps.
        assert_eq!(t.setpoint(150), Interp::Setpoint { steps: [500, 0, 0, 0] });
        assert_eq!(t.setpoint(125), Interp::Setpoint { steps: [250, 0, 0, 0] });
    }

    #[test]
    fn past_the_last_checkpoint_is_an_underrun_holding_position() {
        let mut t = Trajectory::<8>::new();
        t.push(cp(100, 0)).expect("push");
        t.push(cp(200, 1000)).expect("push");
        t.advance_to(300);
        assert_eq!(
            t.setpoint(300),
            Interp::Underrun { hold: [1000, 0, 0, 0] },
            "must hold the last position, never extrapolate past it"
        );
    }

    #[test]
    fn advance_to_drops_consumed_segments_and_makes_room() {
        let mut t = Trajectory::<3>::new();
        t.push(cp(100, 0)).expect("push");
        t.push(cp(200, 100)).expect("push");
        t.push(cp(300, 200)).expect("push");
        assert!(t.is_full());
        t.advance_to(250); // segment [200,300] straddles now; [100,200] popped
        assert_eq!(t.len(), 2);
        assert!(!t.is_full());
        t.push(cp(400, 300)).expect("room after advancing");
    }

    #[test]
    fn checkpoints_must_move_forward_in_time() {
        let mut t = Trajectory::<8>::new();
        t.push(cp(100, 0)).expect("push");
        assert_eq!(t.push(cp(100, 5)), Err(PushError::NotMonotonic { got: 100, last: 100 }));
        assert_eq!(t.push(cp(90, 5)), Err(PushError::NotMonotonic { got: 90, last: 100 }));
    }

    #[test]
    fn monotonicity_is_enforced_even_across_a_drained_buffer() {
        let mut t = Trajectory::<8>::new();
        t.push(cp(100, 0)).expect("push");
        t.push(cp(200, 100)).expect("push");
        t.advance_to(500); // drains to the last checkpoint
                           // A new checkpoint in the past relative to what was already consumed is refused.
        assert!(matches!(t.push(cp(150, 5)), Err(PushError::NotMonotonic { .. })));
        assert!(t.push(cp(600, 5)).is_ok());
    }

    #[test]
    fn a_full_buffer_refuses_further_pushes() {
        let mut t = Trajectory::<2>::new();
        t.push(cp(100, 0)).expect("push");
        t.push(cp(200, 1)).expect("push");
        assert_eq!(t.push(cp(300, 2)), Err(PushError::Full));
    }

    #[test]
    fn a_single_checkpoint_holds_then_underruns() {
        let mut t = Trajectory::<8>::new();
        t.push(cp(100, 500)).expect("push");
        assert_eq!(t.setpoint(50), Interp::Setpoint { steps: [500, 0, 0, 0] });
        assert_eq!(t.setpoint(150), Interp::Underrun { hold: [500, 0, 0, 0] });
    }
}
