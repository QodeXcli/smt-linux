//! The automatic board cycle: take a board in, place it, send it down the line.
//!
//! [`smt_contract::conveyor`] models what the rails *can* do — run, stop, jog, hand over —
//! and every one of its commands is something a person or a caller issues. That is enough
//! to test a conveyor and not enough to run a shift. This module is the part that decides
//! **by itself**: upstream has a board, so take it; the board is under the gantry, so hold
//! it; the job is finished and downstream is ready, so send it on; the machine is empty
//! again, so take the next one.
//!
//! That loop is what makes this an inline machine rather than a bench unit somebody feeds
//! by hand.
//!
//! # Waiting is normal; waiting forever is a fault
//!
//! A line machine spends much of its life blocked — starved of boards from upstream, or
//! blocked because downstream is full. Neither is an error, and neither should stop the
//! machine. But a wait that goes on past its bound is not a busy line, it is a jammed
//! board, a stalled neighbour, or a signal that never arrived, and it must surface rather
//! than look like patience. So every wait in [`BoardCycle`] carries a bound from
//! [`LineTiming`], and exceeding one produces [`CycleAction::Fault`] — once, not on a
//! loop, so an operator sees a cause and not a thousand identical lines.
//!
//! # ⚠ What the machine cannot see, and what this does about it
//!
//! No board sensor is mapped in our firmware on any section, and neither is the board
//! stop/clamp (`smt_contract::conveyor::TransportGap`, `docs/SCHEMATIC-WORKSHEET.md`). So:
//!
//! * **Arrival is dead reckoning.** With no sensor, "the board has reached the placement
//!   section" is `infeed_travel` having elapsed — a guess calibrated by a stopwatch, not a
//!   measurement. [`BoardCycle::arrival_is_measured`] returns `false` while that is the
//!   case, and it is `false` on this machine today.
//! * **"In place" is an assertion.** Nothing confirms the board is arrested and held, so
//!   a board that slipped after the rails stopped places every part on it out by however
//!   far it slipped. This module cannot detect that. It can only refuse to pretend
//!   otherwise, which is what [`CycleStatus::placement_confidence`] is for.
//!
//! Neither is a reason to refuse to run — the legacy machine runs this way today — but a
//! caller that treats a dead-reckoned arrival as a measured one has lost the distinction
//! the hardware actually has.
//!
//! # ⚠ Safety
//!
//! This module starts rails moving without a person asking. Every command still goes
//! through [`smt_contract::conveyor::Conveyor::command`], so it still passes the same arm
//! gate as the rest of the machine and still refuses to move a board while a head is not
//! parked. What automation changes is that nobody is necessarily watching when the rails
//! start. There is no guard over them, and this machine's only automatic stop is a
//! person's hand on the E-stop — single channel, no external device monitoring
//! (`docs/SAFETY-RESIDUALS.md`). A stop is never refused, including by this sequencer:
//! [`BoardCycle::halt`] stops the rails whatever state the cycle is in.

use smt_contract::conveyor::{
    BoardPosition, Conveyor, InlineOutputs, RailSection, SignalTower, TransportCommand,
    TransportRefusal,
};
use smt_contract::fault::FaultCode;
use smt_contract::safety_state::SafetySnapshot;
use smt_contract::time::{CycleStamp, DurationNs, TimePoint};

/// What the placement side is doing with the board currently in the machine.
///
/// Supplied by the supervisor each tick; this module never infers it. A cycle that
/// guessed the job was finished would send a half-placed board down the line.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PlacementState {
    /// Nothing to do — no board, or the board has not been handed over yet.
    #[default]
    Idle,
    /// Placement is running on the board currently held.
    Running,
    /// Placement has finished with the board currently held; it may be sent on.
    Finished,
}

/// How long each wait may last before it stops being normal.
///
/// There is deliberately no `Default`. A line's timings are a property of that line — the
/// rail speed, the length of the sections, how fast the neighbours are — and a default
/// would be a number invented on the operator's behalf (Axiom A6). Measure them with a
/// stopwatch on the machine and pass them in.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LineTiming {
    /// How long the board takes to travel from the upstream hand-over to under the gantry.
    ///
    /// ⚠ With no placement-section sensor mapped, this is also *how arrival is decided*.
    /// Too short and the gantry starts placing onto a board still moving; too long and
    /// every cycle pays for the slack. Time it, do not estimate it.
    pub infeed_travel: DurationNs,
    /// How long the board takes to clear the outfeed once handed on.
    pub outfeed_travel: DurationNs,
    /// How long the machine may sit starved — upstream has offered nothing — before that
    /// is reported as a line stall rather than a quiet spell.
    pub starved_timeout: DurationNs,
    /// How long the machine may sit blocked — downstream not ready — before the same.
    pub blocked_timeout: DurationNs,
    /// How long a board may be in motion (in or out) past its expected travel before it
    /// is treated as jammed.
    pub jam_margin: DurationNs,
}

/// Why the cycle stopped being able to continue.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CycleFault {
    /// A board was commanded in or out and did not arrive within its travel time plus the
    /// jam margin.
    ///
    /// ⚠ On a machine with no board sensors this is *inferred from the clock*. It catches
    /// a board that never moved; it cannot catch a board that moved to the wrong place.
    BoardJam {
        /// Which section it was travelling through when the clock ran out.
        section: RailSection,
    },
    /// Upstream offered no board for longer than [`LineTiming::starved_timeout`].
    LineStarved,
    /// Downstream stayed not-ready for longer than [`LineTiming::blocked_timeout`].
    LineBlocked,
    /// The transport itself refused a command the cycle issued.
    Transport(TransportRefusal),
}

impl CycleFault {
    /// The fault code this raises.
    #[must_use]
    pub const fn fault(self) -> FaultCode {
        match self {
            // A jam is the transport failing to do what it was told, which is what the
            // board-transport code is for.
            CycleFault::BoardJam { .. } => FaultCode::BoardTransportRefused,
            // Starved and blocked are the *line's* state, not this machine's failure.
            // They are reported so an operator sees why nothing is happening; the machine
            // is not broken, so they stay on the same code rather than inventing one.
            CycleFault::LineStarved | CycleFault::LineBlocked => FaultCode::BoardTransportRefused,
            CycleFault::Transport(refusal) => refusal.fault(),
        }
    }

    /// Whether this is the line's condition rather than this machine's failure.
    ///
    /// An operator reads these two very differently: "the machine jammed" sends somebody
    /// to this machine, "the line is blocked" sends them to the next one down.
    #[must_use]
    pub const fn is_line_condition(self) -> bool {
        matches!(self, CycleFault::LineStarved | CycleFault::LineBlocked)
    }
}

/// What the cycle did, or wants done, this tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CycleAction {
    /// Nothing to do; the machine is waiting on the line or on placement.
    Waiting(WaitingOn),
    /// A board is being drawn in.
    Loading,
    /// A board is held under the gantry. **Placement may start.**
    ///
    /// The supervisor acts on this by running the job; the cycle will not move the board
    /// again until [`PlacementState::Finished`] comes back.
    ReadyToPlace,
    /// A board is on its way out.
    Unloading,
    /// A board has left and the machine is empty again.
    BoardCompleted,
    /// The cycle cannot continue.
    Fault(CycleFault),
}

/// What the machine is waiting for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WaitingOn {
    /// No board offered by upstream.
    Upstream,
    /// The board is travelling in.
    Infeed,
    /// Placement is running.
    Placement,
    /// Downstream is not ready to take the board.
    Downstream,
    /// The board is travelling out.
    Outfeed,
}

/// How much the machine can actually vouch for the board's position.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlacementConfidence {
    /// Sensors saw the board arrive and the clamp is driven by our firmware.
    Measured,
    /// Arrival was inferred from the clock, or the clamp is not mapped, or both.
    ///
    /// ⚠ The state of this machine today. Placement onto a board in this state is what
    /// the legacy machine has always done; what is new is that the software says so, and
    /// that fiducial vision ([`smt_planner::fiducial`]) is where the confidence actually
    /// comes from.
    DeadReckoned,
}

/// A snapshot of where the cycle is, for the operator display and the evidence archive.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CycleStatus {
    /// What the cycle did this tick.
    pub action: CycleAction,
    /// Where the board is believed to be.
    pub position: BoardPosition,
    /// What this machine is telling the line.
    pub outputs: InlineOutputs,
    /// The lamps.
    pub tower: SignalTower,
    /// How far the board's position can be trusted.
    pub placement_confidence: PlacementConfidence,
    /// Boards completed since the cycle started.
    pub boards_completed: u64,
}

/// The automatic cycle.
///
/// Drive it by calling [`BoardCycle::tick`] every supervisory cycle. It owns the
/// [`Conveyor`] so that nothing else can move the rails behind its back — a sequencer
/// whose state and whose hardware disagree is the classic way a board ends up half in the
/// machine.
#[derive(Debug, Clone)]
pub struct BoardCycle {
    conveyor: Conveyor,
    timing: LineTiming,
    /// When the current wait or travel started.
    phase_started: TimePoint,
    /// Set once a fault has been reported, so it is reported once and not every tick.
    faulted: Option<CycleFault>,
    boards_completed: u64,
}

impl BoardCycle {
    /// Start a cycle around a conveyor, as of `now`.
    #[must_use]
    pub const fn new(conveyor: Conveyor, timing: LineTiming, now: TimePoint) -> Self {
        Self { conveyor, timing, phase_started: now, faulted: None, boards_completed: 0 }
    }

    /// The conveyor, for display and for the evidence archive.
    #[must_use]
    pub const fn conveyor(&self) -> &Conveyor {
        &self.conveyor
    }

    /// How many boards have been completed since the cycle started.
    #[must_use]
    pub const fn boards_completed(&self) -> u64 {
        self.boards_completed
    }

    /// Whether the board's arrival under the gantry is *measured* rather than timed.
    ///
    /// ⚠ `false` on this machine: no placement-section sensor is mapped, so arrival is
    /// [`LineTiming::infeed_travel`] elapsing. Mapping that one input is the single
    /// cheapest accuracy improvement available to this conveyor.
    #[must_use]
    pub fn arrival_is_measured(&self) -> bool {
        self.conveyor.sensor(RailSection::Placement).is_observable()
    }

    /// How far the board's position can be trusted right now.
    #[must_use]
    pub fn placement_confidence(&self) -> PlacementConfidence {
        if self.arrival_is_measured() && self.conveyor.gaps().is_empty() {
            PlacementConfidence::Measured
        } else {
            PlacementConfidence::DeadReckoned
        }
    }

    /// Stop every rail, whatever the cycle was doing, and latch nothing.
    ///
    /// ⚠ Always succeeds. A sequencer that could refuse a stop because it was "mid-phase"
    /// would be a second way for this machine to keep moving when somebody wants it to
    /// stop, and it already has too few ways to stop.
    pub fn halt(&mut self, safety: &SafetySnapshot, cycle: CycleStamp) {
        // `StopAll` is admitted unconditionally by the contract; the result cannot be an
        // error, and treating it as one here would invite a caller to skip the stop.
        let _ = self.conveyor.command(TransportCommand::StopAll, safety, cycle, false);
    }

    /// Clear a reported fault so the cycle will try again.
    ///
    /// Deliberately separate from [`BoardCycle::tick`]: a jam that clears itself because
    /// the next tick came round is a jam nobody looked at.
    pub const fn acknowledge_fault(&mut self, now: TimePoint) {
        self.faulted = None;
        self.phase_started = now;
    }

    /// The fault currently standing, if any.
    #[must_use]
    pub const fn standing_fault(&self) -> Option<CycleFault> {
        self.faulted
    }

    /// Advance the cycle one tick.
    ///
    /// `head_parked` is the caller's statement that every nozzle is clear of the board; it
    /// is passed straight through to the transport, which refuses to move a board without
    /// it.
    pub fn tick(
        &mut self,
        now: TimePoint,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
        placement: PlacementState,
        head_parked: bool,
    ) -> CycleStatus {
        let action = self.step(now, safety, cycle, placement, head_parked);
        CycleStatus {
            action,
            position: self.conveyor.position(),
            outputs: self.conveyor.outputs(),
            tower: tower_for(action),
            placement_confidence: self.placement_confidence(),
            boards_completed: self.boards_completed,
        }
    }

    fn step(
        &mut self,
        now: TimePoint,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
        placement: PlacementState,
        head_parked: bool,
    ) -> CycleAction {
        if let Some(fault) = self.faulted {
            return CycleAction::Fault(fault);
        }
        let elapsed = now.duration_since(self.phase_started);

        match self.conveyor.position() {
            BoardPosition::None => self.step_empty(now, safety, cycle, head_parked, elapsed),
            BoardPosition::Entering => self.step_entering(now, safety, cycle, head_parked, elapsed),
            BoardPosition::InPlacementSection | BoardPosition::InPlace => {
                self.step_holding(now, safety, cycle, placement, head_parked, elapsed)
            }
            BoardPosition::Leaving => self.step_leaving(now, elapsed),
        }
    }

    /// Empty: take the next board when upstream offers one.
    fn step_empty(
        &mut self,
        now: TimePoint,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
        head_parked: bool,
        elapsed: DurationNs,
    ) -> CycleAction {
        if !self.conveyor.inline().upstream_board_available {
            // Starved. Normal on a line — until it is not.
            if elapsed.as_millis() > self.timing.starved_timeout.as_millis() {
                return self.raise(CycleFault::LineStarved);
            }
            return CycleAction::Waiting(WaitingOn::Upstream);
        }
        match self.conveyor.command(TransportCommand::LoadBoard, safety, cycle, head_parked) {
            Ok(()) => {
                self.phase_started = now;
                CycleAction::Loading
            }
            // A head that is not parked is not a fault: the gantry is finishing something
            // and the board can wait a tick. Anything else is.
            Err(TransportRefusal::HeadNotParked) => CycleAction::Waiting(WaitingOn::Upstream),
            Err(refusal) => self.raise(CycleFault::Transport(refusal)),
        }
    }

    /// Travelling in: declare the board in place once it has had time to arrive.
    fn step_entering(
        &mut self,
        now: TimePoint,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
        head_parked: bool,
        elapsed: DurationNs,
    ) -> CycleAction {
        // A fitted sensor is the authority; without one, the clock is all there is.
        let arrived = if self.arrival_is_measured() {
            self.conveyor.sensor(RailSection::Placement).is_occupied()
        } else {
            elapsed.as_millis() >= self.timing.infeed_travel.as_millis()
        };
        if !arrived {
            let deadline =
                self.timing.infeed_travel.as_millis() + self.timing.jam_margin.as_millis();
            if elapsed.as_millis() > deadline {
                return self.raise(CycleFault::BoardJam { section: RailSection::Infeed });
            }
            return CycleAction::Waiting(WaitingOn::Infeed);
        }
        match self.conveyor.command(TransportCommand::DeclareInPlace, safety, cycle, head_parked) {
            Ok(()) => {
                self.phase_started = now;
                CycleAction::ReadyToPlace
            }
            Err(TransportRefusal::HeadNotParked) => CycleAction::Waiting(WaitingOn::Infeed),
            Err(refusal) => self.raise(CycleFault::Transport(refusal)),
        }
    }

    /// Holding: wait for placement, then hand the board on when downstream will take it.
    fn step_holding(
        &mut self,
        now: TimePoint,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
        placement: PlacementState,
        head_parked: bool,
        elapsed: DurationNs,
    ) -> CycleAction {
        // Placement's state is the supervisor's to report. The cycle never decides the
        // job is done — a guess there sends a half-placed board down the line.
        if placement != PlacementState::Finished {
            return CycleAction::ReadyToPlace;
        }
        if !self.conveyor.inline().downstream_ready {
            if elapsed.as_millis() > self.timing.blocked_timeout.as_millis() {
                return self.raise(CycleFault::LineBlocked);
            }
            return CycleAction::Waiting(WaitingOn::Downstream);
        }
        match self.conveyor.command(TransportCommand::UnloadBoard, safety, cycle, head_parked) {
            Ok(()) => {
                self.phase_started = now;
                CycleAction::Unloading
            }
            Err(TransportRefusal::HeadNotParked) => CycleAction::Waiting(WaitingOn::Placement),
            Err(refusal) => self.raise(CycleFault::Transport(refusal)),
        }
    }

    /// Travelling out: the board is gone once the outfeed says so, or once it has had
    /// time to clear.
    fn step_leaving(&mut self, now: TimePoint, elapsed: DurationNs) -> CycleAction {
        let outfeed = self.conveyor.sensor(RailSection::Outfeed);
        let cleared = if outfeed.is_observable() {
            outfeed.is_clear()
        } else {
            elapsed.as_millis() >= self.timing.outfeed_travel.as_millis()
        };
        if !cleared {
            let deadline =
                self.timing.outfeed_travel.as_millis() + self.timing.jam_margin.as_millis();
            if elapsed.as_millis() > deadline {
                return self.raise(CycleFault::BoardJam { section: RailSection::Outfeed });
            }
            return CycleAction::Waiting(WaitingOn::Outfeed);
        }
        match self.conveyor.note_board_cleared() {
            Ok(()) => {
                self.phase_started = now;
                self.boards_completed = self.boards_completed.saturating_add(1);
                CycleAction::BoardCompleted
            }
            Err(refusal) => self.raise(CycleFault::Transport(refusal)),
        }
    }

    fn raise(&mut self, fault: CycleFault) -> CycleAction {
        self.faulted = Some(fault);
        CycleAction::Fault(fault)
    }
}

/// The lamps for a given action.
///
/// Green while the machine is doing something, amber while it is waiting on the line or
/// on itself, red flashing on a fault. Amber for *waiting* rather than dark is the point:
/// a dark tower reads as "off" from across the shop, and a machine that is starved looks
/// exactly like a machine that is finished.
#[must_use]
pub fn tower_for(action: CycleAction) -> SignalTower {
    match action {
        CycleAction::Loading
        | CycleAction::ReadyToPlace
        | CycleAction::Unloading
        | CycleAction::BoardCompleted => SignalTower::running(),
        CycleAction::Waiting(_) => SignalTower::waiting(),
        CycleAction::Fault(_) => SignalTower::faulted(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::conveyor::{InlineSignals, Lamp, SensorReading};
    use smt_contract::safety_state::SafetySnapshot;

    const CYCLE: CycleStamp = CycleStamp(7);

    fn safety() -> SafetySnapshot {
        SafetySnapshot::as_built(CYCLE)
    }

    fn timing() -> LineTiming {
        LineTiming {
            infeed_travel: DurationNs::from_millis(1_000),
            outfeed_travel: DurationNs::from_millis(800),
            starved_timeout: DurationNs::from_millis(30_000),
            blocked_timeout: DurationNs::from_millis(20_000),
            jam_margin: DurationNs::from_millis(2_000),
        }
    }

    fn at(ms: u64) -> TimePoint {
        TimePoint::from_nanos(ms * 1_000_000)
    }

    fn line_ready(c: &mut Conveyor) {
        c.observe_inline(InlineSignals { upstream_board_available: true, downstream_ready: true });
    }

    fn cycle_at(ms: u64) -> BoardCycle {
        BoardCycle::new(Conveyor::as_built(), timing(), at(ms))
    }

    #[test]
    fn an_empty_machine_with_no_board_offered_waits_on_upstream() {
        let mut bc = cycle_at(0);
        let s = bc.tick(at(10), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Waiting(WaitingOn::Upstream));
        assert!(s.outputs.ready_to_receive, "an empty stopped machine says so to the line");
        assert_eq!(s.tower.yellow, Lamp::On, "waiting is amber, not dark");
        assert_eq!(s.tower.green, Lamp::Off);
    }

    #[test]
    fn a_whole_board_runs_end_to_end_without_anyone_asking() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));

        // Upstream offers a board: the machine takes it by itself.
        let s = bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Loading);
        assert_eq!(s.position, BoardPosition::Entering);
        assert!(!s.outputs.ready_to_receive, "a machine drawing a board in is not ready");

        // Still travelling.
        let s = bc.tick(at(400), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Waiting(WaitingOn::Infeed));

        // Arrived: held, and placement may start.
        let s = bc.tick(at(1_000), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::ReadyToPlace);
        assert_eq!(s.position, BoardPosition::InPlace);
        assert!(bc.conveyor().ready_for_placement());

        // Placement running: the board does not move.
        let s = bc.tick(at(4_000), &safety(), CYCLE, PlacementState::Running, false);
        assert_eq!(s.action, CycleAction::ReadyToPlace);
        assert_eq!(s.position, BoardPosition::InPlace);

        // Finished: sent on.
        let s = bc.tick(at(9_000), &safety(), CYCLE, PlacementState::Finished, true);
        assert_eq!(s.action, CycleAction::Unloading);
        assert_eq!(s.position, BoardPosition::Leaving);
        assert!(s.outputs.board_available);

        // Cleared: empty again, and ready for the next one.
        let s = bc.tick(at(9_800), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::BoardCompleted);
        assert_eq!(s.position, BoardPosition::None);
        assert_eq!(s.boards_completed, 1);

        // And it starts the next board on its own.
        let s = bc.tick(at(9_810), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Loading);
    }

    #[test]
    fn boards_keep_coming_for_as_long_as_the_line_feeds_them() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));
        let mut t = 0_u64;
        for _ in 0..3 {
            assert_eq!(
                bc.tick(at(t), &safety(), CYCLE, PlacementState::Idle, true).action,
                CycleAction::Loading
            );
            t += 1_000;
            bc.tick(at(t), &safety(), CYCLE, PlacementState::Idle, true);
            t += 2_000;
            bc.tick(at(t), &safety(), CYCLE, PlacementState::Finished, true);
            t += 800;
            bc.tick(at(t), &safety(), CYCLE, PlacementState::Idle, true);
        }
        assert_eq!(bc.boards_completed(), 3, "three boards, no operator");
    }

    #[test]
    fn the_board_does_not_leave_until_placement_says_it_is_finished() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));
        bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);
        bc.tick(at(1_000), &safety(), CYCLE, PlacementState::Idle, true);

        // Hours of Running, and it never moves. ⚠ The cycle never decides the job is done.
        for t in [2_000, 60_000, 600_000] {
            let s = bc.tick(at(t), &safety(), CYCLE, PlacementState::Running, true);
            assert_eq!(s.action, CycleAction::ReadyToPlace);
            assert_eq!(s.position, BoardPosition::InPlace);
        }
    }

    #[test]
    fn a_blocked_downstream_holds_the_board_and_then_reports_it() {
        let mut bc = cycle_at(0);
        bc_conveyor(&mut bc).observe_inline(InlineSignals {
            upstream_board_available: true,
            downstream_ready: false,
        });
        bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);
        bc.tick(at(1_000), &safety(), CYCLE, PlacementState::Idle, true);

        // Blocked is normal: hold the board, amber, no fault.
        let s = bc.tick(at(5_000), &safety(), CYCLE, PlacementState::Finished, true);
        assert_eq!(s.action, CycleAction::Waiting(WaitingOn::Downstream));
        assert_eq!(s.position, BoardPosition::InPlace);
        assert_eq!(s.tower.yellow, Lamp::On);

        // Past the bound it is a line condition, reported once.
        let s = bc.tick(at(40_000), &safety(), CYCLE, PlacementState::Finished, true);
        assert_eq!(s.action, CycleAction::Fault(CycleFault::LineBlocked));
        assert!(CycleFault::LineBlocked.is_line_condition(), "send someone to the next machine");
        assert_eq!(s.tower.red, Lamp::Flashing);
    }

    #[test]
    fn a_starved_line_is_reported_but_only_after_its_bound() {
        let mut bc = cycle_at(0);
        let s = bc.tick(at(29_000), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Waiting(WaitingOn::Upstream), "a quiet spell");
        let s = bc.tick(at(31_000), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Fault(CycleFault::LineStarved));
    }

    #[test]
    fn a_fault_is_reported_once_and_not_every_tick_until_someone_clears_it() {
        let mut bc = cycle_at(0);
        let first = bc.tick(at(31_000), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(first.action, CycleAction::Fault(CycleFault::LineStarved));
        assert_eq!(bc.standing_fault(), Some(CycleFault::LineStarved));

        // It stays standing rather than re-raising, and the machine does not quietly
        // resume when the condition passes.
        line_ready(bc_conveyor(&mut bc));
        let s = bc.tick(at(31_100), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Fault(CycleFault::LineStarved));
        assert_eq!(s.position, BoardPosition::None, "nothing moved");

        bc.acknowledge_fault(at(32_000));
        let s = bc.tick(at(32_010), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Loading, "now it may try again");
    }

    #[test]
    fn a_board_that_never_arrives_is_a_jam_not_an_indefinite_wait() {
        let mut bc = cycle_at(0);
        // The placement sensor is fitted and sees nothing, so the clock is the only
        // evidence — and it runs out.
        bc_conveyor(&mut bc).observe(RailSection::Placement, SensorReading::Clear);
        line_ready(bc_conveyor(&mut bc));
        bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);

        let s = bc.tick(at(2_500), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Waiting(WaitingOn::Infeed), "still inside the margin");
        let s = bc.tick(at(3_500), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(
            s.action,
            CycleAction::Fault(CycleFault::BoardJam { section: RailSection::Infeed })
        );
        assert!(!CycleFault::BoardJam { section: RailSection::Infeed }.is_line_condition());
    }

    #[test]
    fn a_fitted_sensor_beats_the_clock_in_both_directions() {
        let mut bc = cycle_at(0);
        // Clear at the start, so the load is admitted at all.
        bc_conveyor(&mut bc).observe(RailSection::Placement, SensorReading::Clear);
        line_ready(bc_conveyor(&mut bc));
        assert_eq!(
            bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true).action,
            CycleAction::Loading
        );
        // The board arrives early and the sensor sees it: arrival does not wait out the
        // travel time the clock would have insisted on.
        bc_conveyor(&mut bc).observe(RailSection::Placement, SensorReading::Occupied);
        let s = bc.tick(at(10), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::ReadyToPlace, "measured arrival, 10 ms not 1000");
        assert!(bc.arrival_is_measured());
    }

    #[test]
    fn on_this_machine_the_boards_position_is_dead_reckoned_and_says_so() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));
        // ⚠ No sensor mapped anywhere: arrival is the clock and the clamp is unmapped.
        assert!(!bc.arrival_is_measured());
        let s = bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.placement_confidence, PlacementConfidence::DeadReckoned);
    }

    #[test]
    fn a_head_that_is_not_parked_delays_the_board_rather_than_faulting_the_cycle() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));
        // ⚠ The transport refuses to move a board under a head that is down; the cycle
        // treats that as "not yet", because the gantry is finishing something.
        let s = bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, false);
        assert_eq!(s.action, CycleAction::Waiting(WaitingOn::Upstream));
        assert_eq!(s.position, BoardPosition::None);
        assert!(bc.standing_fault().is_none(), "not a fault — the gantry is just busy");

        let s = bc.tick(at(10), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(s.action, CycleAction::Loading);
    }

    #[test]
    fn a_halt_stops_the_rails_whatever_the_cycle_was_doing() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));
        bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);
        assert_ne!(
            bc.conveyor().motion(RailSection::Infeed),
            smt_contract::conveyor::RailMotion::Stopped
        );
        // ⚠ Never refused, mid-phase or not.
        bc.halt(&safety(), CYCLE);
        for section in RailSection::ALL {
            assert_eq!(bc.conveyor().motion(section), smt_contract::conveyor::RailMotion::Stopped);
        }
    }

    #[test]
    fn a_transport_refusal_the_cycle_cannot_handle_becomes_a_fault_with_its_reason() {
        let mut bc = cycle_at(0);
        line_ready(bc_conveyor(&mut bc));
        // The placement section already holds a board, so a load is refused as occupied.
        bc_conveyor(&mut bc).observe(RailSection::Placement, SensorReading::Occupied);
        let s = bc.tick(at(0), &safety(), CYCLE, PlacementState::Idle, true);
        assert_eq!(
            s.action,
            CycleAction::Fault(CycleFault::Transport(TransportRefusal::SectionOccupied(
                RailSection::Placement
            )))
        );
        assert_eq!(
            CycleFault::Transport(TransportRefusal::SectionOccupied(RailSection::Placement))
                .fault(),
            FaultCode::BoardTransportRefused
        );
    }

    #[test]
    fn the_tower_says_running_waiting_or_faulted_and_never_two_at_once() {
        for action in [
            CycleAction::Loading,
            CycleAction::ReadyToPlace,
            CycleAction::Unloading,
            CycleAction::BoardCompleted,
            CycleAction::Waiting(WaitingOn::Upstream),
            CycleAction::Fault(CycleFault::LineStarved),
        ] {
            let t = tower_for(action);
            let lit = [t.red, t.yellow, t.green].iter().filter(|l| **l != Lamp::Off).count();
            assert_eq!(lit, 1, "exactly one lamp for {action:?}");
        }
    }

    /// Reach into the cycle's conveyor to set up line signals and sensors in tests.
    ///
    /// Production code has no such accessor on purpose: the cycle owns the conveyor so
    /// nothing can move the rails behind its back.
    fn bc_conveyor(bc: &mut BoardCycle) -> &mut Conveyor {
        &mut bc.conveyor
    }
}
