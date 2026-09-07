//! Host-side holder for the digital vacuum switch.
//!
//! The **decision model** — what a shared, digital, NPN switch is entitled to conclude,
//! and why a multi-head pick can never yield a per-part `SeatedConfirmed` — lives in
//! `smt_contract::pneumatic` ([`VacuumSwitch`], [`SwitchVerdict`], [`PickBreadth`]). This
//! module owns none of that logic; it only holds the state the host feeds that function:
//! the current pick phase, the breadth of the pick in flight, and the latest switch
//! reading. The reading itself comes from the firmware's `read_vacuum_switch()` reported
//! over the link (polarity already normalised to "vacuum achieved: yes/no" at the HAL).
//!
//! It is the vacuum counterpart to [`crate::motion::MotionTracker`]: a testable seam that
//! is ready for the firmware to feed once the vacuum-status path is decoded from a
//! port-2000 capture.

use smt_contract::pneumatic::{
    PickBreadth, PickPhase, SwitchVerdict, VacuumSwitch, VacuumSwitchReading,
};
use smt_contract::time::{CycleStamp, TimePoint};

/// Tracks the live vacuum-switch state and delegates the verdict to the contract's
/// [`VacuumSwitch`]. Holds no socket — the receive loop feeds it — so it is fully
/// host-testable.
#[derive(Debug, Clone)]
pub struct VacuumTracker {
    switch: VacuumSwitch,
    phase: PickPhase,
    breadth: Option<PickBreadth>,
    last: Option<VacuumSwitchReading>,
}

impl VacuumTracker {
    /// A tracker with the switch's configured acquisition grace. It starts [`PickPhase::Idle`]
    /// with no pick in flight, so its verdict is silent until a pick begins.
    #[must_use]
    pub fn new(switch: VacuumSwitch) -> Self {
        Self {
            switch,
            phase: PickPhase::Idle,
            breadth: None,
            last: None,
        }
    }

    /// Begin a pick at a stated [`PickBreadth`]. The breadth scopes what the shared switch
    /// may conclude — a multi-head pick can never confirm a single nozzle seated.
    pub fn begin_pick(&mut self, breadth: PickBreadth) {
        self.breadth = Some(breadth);
    }

    /// End the pick in flight: back to [`PickPhase::Idle`], no breadth, readings ignored.
    pub fn end_pick(&mut self) {
        self.phase = PickPhase::Idle;
        self.breadth = None;
    }

    /// Advance the pick phase (settling → verifying → carrying → releasing).
    pub fn set_phase(&mut self, phase: PickPhase) {
        self.phase = phase;
    }

    /// Record a normalised switch reading (`asserted` = vacuum achieved) from firmware.
    pub fn note_switch(&mut self, asserted: bool, received_at: TimePoint, cycle: CycleStamp) {
        self.last = Some(VacuumSwitchReading { asserted, received_at, cycle });
    }

    /// The current verdict: the latest reading evaluated in the current phase and breadth.
    /// `None` until both a reading and a pick breadth exist. A [`SwitchVerdict::Trip`]
    /// must be handed to the fault engine — requesting a stop is not performing one.
    #[must_use]
    pub fn verdict(&self) -> Option<SwitchVerdict> {
        let reading = self.last.as_ref()?;
        let breadth = self.breadth?;
        Some(self.switch.evaluate(self.phase, breadth, reading))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::pneumatic::HeadId;
    use smt_contract::time::DurationNs;

    fn switch() -> VacuumSwitch {
        VacuumSwitch { acquisition_grace: DurationNs::from_millis(50) }
    }
    fn tp(ms: u64) -> TimePoint {
        TimePoint::from_nanos(ms * 1_000_000)
    }

    #[test]
    fn silent_until_a_pick_and_a_reading_exist() {
        let mut v = VacuumTracker::new(switch());
        assert!(v.verdict().is_none()); // no pick, no reading
        v.begin_pick(PickBreadth::SingleHead(HeadId(0)));
        assert!(v.verdict().is_none()); // still no reading
    }

    #[test]
    fn single_head_verifying_asserted_confirms_that_nozzle() {
        let mut v = VacuumTracker::new(switch());
        v.begin_pick(PickBreadth::SingleHead(HeadId(3)));
        v.set_phase(PickPhase::Verifying { vacuum_on_at: tp(0) });
        v.note_switch(true, tp(10), CycleStamp(1));
        assert_eq!(v.verdict(), Some(SwitchVerdict::SeatedConfirmed { head: HeadId(3) }));
    }

    #[test]
    fn multi_head_asserted_only_claims_the_manifold_not_each_part() {
        let mut v = VacuumTracker::new(switch());
        v.begin_pick(PickBreadth::MultiHead { heads: 6 });
        v.set_phase(PickPhase::Verifying { vacuum_on_at: tp(0) });
        v.note_switch(true, tp(10), CycleStamp(1));
        // Never SeatedConfirmed on multi-head — the masking-safe verdict.
        assert_eq!(v.verdict(), Some(SwitchVerdict::ManifoldVacuumPresent { heads: 6 }));
    }

    #[test]
    fn vacuum_lost_while_carrying_trips() {
        let mut v = VacuumTracker::new(switch());
        v.begin_pick(PickBreadth::SingleHead(HeadId(0)));
        v.set_phase(PickPhase::Carrying);
        v.note_switch(false, tp(100), CycleStamp(2));
        assert!(matches!(v.verdict(), Some(SwitchVerdict::Trip { .. })));
    }

    #[test]
    fn ending_a_pick_silences_the_verdict() {
        let mut v = VacuumTracker::new(switch());
        v.begin_pick(PickBreadth::SingleHead(HeadId(0)));
        v.note_switch(true, tp(10), CycleStamp(1));
        v.end_pick();
        assert!(v.verdict().is_none());
    }
}
