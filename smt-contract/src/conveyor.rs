//! Board transport: the three-rail conveyor, the inline handshake, and the signal tower.
//!
//! This machine is an **inline three-section placer**, not a standalone bench unit. The
//! vendor UI drives the sections by hand — 前段进板 (infeed), 贴片段传板 (placement
//! section), 后段送板 (outfeed) — and exchanges board-in / board-out signals with the
//! machines either side of it (`docs/VENDOR-APP-FEATURES.md` §3.9). Until this module
//! existed the rewrite modelled no conveyor at all, which meant it could only place onto
//! a board somebody had loaded by hand: correct, and useless in a line.
//!
//! # What is modelled, and what is deliberately absent
//!
//! Modelled here: which section is running, where the board is believed to be, what the
//! upstream and downstream machines are saying, and what the lamps should show. All of it
//! as a total function over data — no I/O, per Axiom A0.
//!
//! **Not** modelled, because nothing in the captured vendor UI or
//! `docs/legacy-system-report.md` says how this machine does it:
//!
//! * the **board stop pin and clamp** in the placement section. Every inline placer has
//!   some way of arresting and holding the board, but which output drives it here is
//!   unknown. [`TransportGap::ClampNotMapped`] records that as data rather than letting
//!   a plausible guess become a commanded output.
//! * **rail width adjustment** for board width. The vendor UI exposes the three sections
//!   only as run/stop.
//! * the **board sensors**. A conveyor that cannot see the board is running open-loop,
//!   and [`SensorReading::NotFitted`] is how that is said out loud — never as `false`,
//!   which would mean "looked, and there is no board".
//!
//! # ⚠ Safety — the conveyor moves, and only a person stops it
//!
//! A running rail is motion: it can trap a hand, and it can carry a board into a nozzle
//! that is already down. This machine's E-stop cuts motor power and its state reaches the
//! controller (owner-confirmed 2026-09-07, `docs/SAFETY-RESIDUALS.md`) — but it is single
//! channel, has no external device monitoring, and there is **no guard interlock over the
//! rails**. Nothing stops a rail automatically except this software, which may itself
//! have failed. So:
//!
//! * [`Conveyor::admits`] refuses to run a section unless the safety snapshot says motion
//!   is permitted *and* the residuals have been acknowledged; and
//! * [`Conveyor::command`] refuses to move a board while the placement head is not parked,
//!   because "the board moved out from under the nozzle" is a collision, not a transport
//!   event.
//!
//! Neither refusal is a stop guarantee. They are software checks in a software path.

use crate::fault::FaultCode;
use crate::safety_state::{ArmRefusal, ArmVerdict, SafetySnapshot};
use crate::time::CycleStamp;

/// One of the three conveyor sections, in the order a board passes through them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum RailSection {
    /// 前段进板 — takes the board from the upstream machine.
    Infeed,
    /// 贴片段传板 — the section under the gantry, where placement happens.
    Placement,
    /// 后段送板 — hands the board to the downstream machine.
    Outfeed,
}

impl RailSection {
    /// The three sections in board-travel order.
    pub const ALL: [RailSection; 3] =
        [RailSection::Infeed, RailSection::Placement, RailSection::Outfeed];

    /// The vendor UI's label for this section, kept so an operator who knows the old
    /// machine recognises the new one.
    #[must_use]
    pub const fn legacy_label(self) -> &'static str {
        match self {
            RailSection::Infeed => "前段进板",
            RailSection::Placement => "贴片段传板",
            RailSection::Outfeed => "后段送板",
        }
    }

    /// The next section a board travels to, or `None` at the outfeed.
    #[must_use]
    pub const fn downstream(self) -> Option<RailSection> {
        match self {
            RailSection::Infeed => Some(RailSection::Placement),
            RailSection::Placement => Some(RailSection::Outfeed),
            RailSection::Outfeed => None,
        }
    }
}

/// A value held once per rail section.
///
/// A three-element array with an index function would do the same job, but this crate
/// forbids indexing in library code — a panic here would abort the host process, and an
/// aborted host is one that can no longer command a stop. Matching on the section makes
/// the compiler prove every section is handled instead.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
struct PerSection<T> {
    infeed: T,
    placement: T,
    outfeed: T,
}

impl<T: Copy> PerSection<T> {
    const fn uniform(value: T) -> Self {
        Self { infeed: value, placement: value, outfeed: value }
    }

    const fn get(&self, section: RailSection) -> T {
        match section {
            RailSection::Infeed => self.infeed,
            RailSection::Placement => self.placement,
            RailSection::Outfeed => self.outfeed,
        }
    }

    const fn set(&mut self, section: RailSection, value: T) {
        match section {
            RailSection::Infeed => self.infeed = value,
            RailSection::Placement => self.placement = value,
            RailSection::Outfeed => self.outfeed = value,
        }
    }

    fn all(&self) -> [T; 3] {
        [self.infeed, self.placement, self.outfeed]
    }
}

/// What a board sensor says.
///
/// The third variant is the point of the type. A conveyor with no sensor is not a
/// conveyor that reports "no board"; it is one that cannot report at all, and a state
/// machine that cannot tell those apart will happily conclude a board has cleared the
/// rail when nothing ever looked (Axiom A6).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SensorReading {
    /// A sensor is fitted and sees a board.
    Occupied,
    /// A sensor is fitted and sees no board.
    Clear,
    /// No sensor is fitted on this section, or its input is not mapped in our firmware.
    NotFitted,
}

impl SensorReading {
    /// Whether this reading positively asserts a board is present.
    ///
    /// [`SensorReading::NotFitted`] is **not** occupancy, and is not absence either.
    #[must_use]
    pub const fn is_occupied(self) -> bool {
        matches!(self, SensorReading::Occupied)
    }

    /// Whether this reading positively asserts the section is empty.
    #[must_use]
    pub const fn is_clear(self) -> bool {
        matches!(self, SensorReading::Clear)
    }

    /// Whether the section can be observed at all.
    #[must_use]
    pub const fn is_observable(self) -> bool {
        !matches!(self, SensorReading::NotFitted)
    }
}

/// What a rail is doing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum RailMotion {
    /// Not driven.
    #[default]
    Stopped,
    /// Driven in the board-travel direction.
    Forward,
    /// Driven against board travel — used to back a board off a stop, never in production.
    Reverse,
}

/// Where the transport believes the board is.
///
/// "Believes" is the operative word: with [`SensorReading::NotFitted`] on every section
/// this is dead reckoning from commands issued, and [`Conveyor::is_position_observed`]
/// says whether it is anything better than that.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum BoardPosition {
    /// No board in the machine.
    #[default]
    None,
    /// A board is being drawn in from upstream.
    Entering,
    /// A board is in the placement section and has not been declared in position.
    InPlacementSection,
    /// A board is in the placement section, arrested and (per the machine's own means)
    /// held. Placement may run.
    InPlace,
    /// A board is being handed to the downstream machine.
    Leaving,
}

/// The SMEMA-style signals exchanged with the machines either side.
///
/// The legacy labels are 联机传板输入 (board-in, from upstream) and 联机送板输出
/// (board-out, to downstream). Two inputs and two outputs, all active-true here; which
/// electrical polarity each carries is a wiring fact for `docs/SCHEMATIC-WORKSHEET.md`
/// and is deliberately not asserted in this crate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct InlineSignals {
    /// Upstream says it has a board ready to hand over.
    pub upstream_board_available: bool,
    /// Downstream says it is ready to accept a board.
    pub downstream_ready: bool,
}

/// The signals this machine asserts back into the line.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct InlineOutputs {
    /// This machine is ready to accept a board from upstream.
    pub ready_to_receive: bool,
    /// This machine has a board ready to hand downstream.
    pub board_available: bool,
}

/// A known gap in what the transport can do or see, carried as data.
///
/// Same rule as [`crate::safety_state::SafetyResidual`]: a gap disappears from this list
/// when the hardware or the firmware mapping changes, not when the code gets tidier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum TransportGap {
    /// No board sensor is fitted or mapped on this section, so its occupancy is dead
    /// reckoning from commands issued.
    NoSensor(RailSection),
    /// The board stop and clamp outputs are not identified in our firmware, so
    /// [`BoardPosition::InPlace`] is asserted by the caller rather than confirmed by the
    /// machine.
    ///
    /// ⚠ This is the serious one: placing onto a board that is not actually clamped puts
    /// every part on that board out by however far it slips.
    ClampNotMapped,
    /// No width adjustment is modelled, so a board of the wrong width is an operator
    /// problem the software cannot see.
    NoWidthAdjustment,
}

impl TransportGap {
    /// A one-line explanation, for the operator-facing residual list.
    #[must_use]
    pub fn describe(self) -> String {
        match self {
            TransportGap::NoSensor(s) => format!(
                "no board sensor on the {} section ({}): its occupancy is inferred, not measured",
                match s {
                    RailSection::Infeed => "infeed",
                    RailSection::Placement => "placement",
                    RailSection::Outfeed => "outfeed",
                },
                s.legacy_label()
            ),
            TransportGap::ClampNotMapped => {
                "the board stop/clamp output is not mapped: 'board in place' is asserted \
                 by the host, not confirmed by the machine"
                    .to_owned()
            }
            TransportGap::NoWidthAdjustment => {
                "rail width is set by hand and is not readable by software".to_owned()
            }
        }
    }
}

/// Why a transport command was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportRefusal {
    /// The safety snapshot does not permit motion. Carries the arm gate's own reason, so
    /// "the conveyor would not run" never reaches the operator without the why.
    MotionNotPermitted(ArmRefusal),
    /// The gantry is not parked clear of the rails, so moving a board risks a collision
    /// with a nozzle that is down.
    HeadNotParked,
    /// The requested move would carry a board into a section that already holds one.
    SectionOccupied(RailSection),
    /// The downstream machine has not said it is ready.
    DownstreamNotReady,
    /// There is no board to move.
    NoBoard,
    /// A board is in the placement section and placement has not finished with it.
    PlacementInProgress,
}

impl TransportRefusal {
    /// The fault this refusal raises if the caller commands it anyway.
    ///
    /// Axiom A2: the code is authoritative, so the mapping lives next to the refusal
    /// rather than being chosen at each call site.
    #[must_use]
    pub const fn fault(self) -> FaultCode {
        match self {
            // A latched E-stop is that fault, not a transport complaint about it.
            TransportRefusal::MotionNotPermitted(ArmRefusal::EstopAsserted) => {
                FaultCode::HardwareEstop
            }
            TransportRefusal::MotionNotPermitted(ArmRefusal::LinkLost) => FaultCode::LinkTimeout,
            TransportRefusal::MotionNotPermitted(_)
            | TransportRefusal::HeadNotParked
            | TransportRefusal::SectionOccupied(_)
            | TransportRefusal::DownstreamNotReady
            | TransportRefusal::NoBoard
            | TransportRefusal::PlacementInProgress => FaultCode::BoardTransportRefused,
        }
    }
}

/// A transport command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportCommand {
    /// Draw a board in from upstream.
    LoadBoard,
    /// Declare the board arrested and held in the placement section.
    ///
    /// ⚠ With [`TransportGap::ClampNotMapped`] standing, this is an *assertion by the
    /// caller*, not a measurement. [`Conveyor::gaps`] keeps saying so.
    DeclareInPlace,
    /// Hand the board to the downstream machine.
    UnloadBoard,
    /// Stop every section now. Always admitted — a stop is never refused.
    StopAll,
    /// Run one section by hand, as the vendor UI's manual test does.
    Jog(RailSection, RailMotion),
}

/// The three lamps on the tower.
///
/// The colours are the vendor's (yellow / green / red). What each *means* is this
/// project's convention, chosen and written down here rather than guessed at each call
/// site; it is an output we define, not calibration we migrate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct SignalTower {
    /// Red: the machine is faulted or has stopped and needs a person.
    pub red: Lamp,
    /// Yellow: attention — idle, starved of boards or material, or waiting on the line.
    pub yellow: Lamp,
    /// Green: running production.
    pub green: Lamp,
}

/// A lamp's state. Flashing is a distinct state, not a caller-side timer, so that the
/// evidence archive records what the operator actually saw.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Lamp {
    /// Dark.
    #[default]
    Off,
    /// Steady.
    On,
    /// Flashing.
    Flashing,
}

impl SignalTower {
    /// The tower for a machine running production normally.
    #[must_use]
    pub const fn running() -> Self {
        Self { red: Lamp::Off, yellow: Lamp::Off, green: Lamp::On }
    }

    /// The tower for a machine that is idle or waiting on the line.
    #[must_use]
    pub const fn waiting() -> Self {
        Self { red: Lamp::Off, yellow: Lamp::On, green: Lamp::Off }
    }

    /// The tower for a machine that has faulted.
    ///
    /// Red flashes rather than sitting steady: a steady red is easy to read as "powered
    /// down", and this machine is neither stopped by hardware nor safe to approach on the
    /// strength of a lamp.
    #[must_use]
    pub const fn faulted() -> Self {
        Self { red: Lamp::Flashing, yellow: Lamp::Off, green: Lamp::Off }
    }

    /// Every lamp dark.
    #[must_use]
    pub const fn dark() -> Self {
        Self { red: Lamp::Off, yellow: Lamp::Off, green: Lamp::Off }
    }
}

/// The conveyor as the host believes it to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Conveyor {
    /// What each section is doing.
    motion: PerSection<RailMotion>,
    /// The latest sensor reading for each section.
    sensors: PerSection<SensorReading>,
    /// Where the board is believed to be.
    position: BoardPosition,
    /// The line signals last read.
    inline: InlineSignals,
    /// Whether the clamp output is mapped in our firmware. `false` on the as-built
    /// machine, which is what raises [`TransportGap::ClampNotMapped`].
    clamp_mapped: bool,
}

impl Conveyor {
    /// The machine as built: three sections, no board sensor mapped, no clamp output
    /// mapped, nothing running, no board.
    ///
    /// Every one of those `NotFitted`s is a statement that our firmware has not yet
    /// identified the input, not that the machine lacks the hardware — the legacy
    /// controller runs this conveyor, so something reads it. Mapping it is a job for
    /// `docs/SCHEMATIC-WORKSHEET.md`.
    #[must_use]
    pub const fn as_built() -> Self {
        Self {
            motion: PerSection::uniform(RailMotion::Stopped),
            sensors: PerSection::uniform(SensorReading::NotFitted),
            position: BoardPosition::None,
            inline: InlineSignals { upstream_board_available: false, downstream_ready: false },
            clamp_mapped: false,
        }
    }

    /// What a section is doing.
    #[must_use]
    pub const fn motion(&self, section: RailSection) -> RailMotion {
        self.motion.get(section)
    }

    /// The latest reading from a section's board sensor.
    #[must_use]
    pub const fn sensor(&self, section: RailSection) -> SensorReading {
        self.sensors.get(section)
    }

    /// Where the board is believed to be.
    #[must_use]
    pub const fn position(&self) -> BoardPosition {
        self.position
    }

    /// The line signals last read.
    #[must_use]
    pub const fn inline(&self) -> InlineSignals {
        self.inline
    }

    /// Whether the board's position is *observed* rather than inferred.
    ///
    /// False on the as-built machine. A caller that needs to know a board really is under
    /// the gantry — the placement supervisor, above all — must treat `false` as "cannot
    /// tell" and get its confidence from somewhere else, typically fiducial vision.
    #[must_use]
    pub fn is_position_observed(&self) -> bool {
        self.sensors.all().iter().all(|s| s.is_observable())
    }

    /// Record a sensor reading. This is the only way occupancy enters the model; the
    /// state machine never writes a sensor value it did not receive.
    pub const fn observe(&mut self, section: RailSection, reading: SensorReading) {
        self.sensors.set(section, reading);
    }

    /// Record the line signals read this cycle.
    pub const fn observe_inline(&mut self, signals: InlineSignals) {
        self.inline = signals;
    }

    /// Declare that our firmware now drives the board stop and clamp.
    ///
    /// ⚠ Setting this is a claim about wiring. It clears
    /// [`TransportGap::ClampNotMapped`], which is the gap that keeps
    /// [`BoardPosition::InPlace`] honest, so it may only be set once the output is
    /// recorded in `docs/SCHEMATIC-WORKSHEET.md`.
    pub const fn declare_clamp_mapped(&mut self, mapped: bool) {
        self.clamp_mapped = mapped;
    }

    /// Every gap standing right now, in a stable order.
    #[must_use]
    pub fn gaps(&self) -> Vec<TransportGap> {
        let mut out = Vec::new();
        for section in RailSection::ALL {
            if !self.sensor(section).is_observable() {
                out.push(TransportGap::NoSensor(section));
            }
        }
        if !self.clamp_mapped {
            out.push(TransportGap::ClampNotMapped);
        }
        out.push(TransportGap::NoWidthAdjustment);
        out
    }

    /// What this machine is telling the line.
    ///
    /// Ready to receive means: no board in the machine and nothing running. Board
    /// available means: the board is on its way out. Both are conservative — a machine
    /// that over-claims readiness collides two boards in the infeed.
    #[must_use]
    pub fn outputs(&self) -> InlineOutputs {
        InlineOutputs {
            ready_to_receive: self.position == BoardPosition::None
                && self.motion.all().iter().all(|m| *m == RailMotion::Stopped),
            board_available: self.position == BoardPosition::Leaving,
        }
    }

    /// Whether the transport may run at all, given the safety posture.
    ///
    /// ⚠ A rail that starts moving stops when this software stops it, or when a person
    /// presses the E-stop. There is no guard over the rails and no second channel
    /// (`docs/SAFETY-RESIDUALS.md`), so this gate is the *only* automatic one there is.
    ///
    /// It deliberately uses the **same** gate as arming the machine
    /// ([`SafetySnapshot::evaluate_arm`]) rather than a weaker conveyor-only one. A rail
    /// that runs under conditions that refuse arming is a second safety path, and a second
    /// path is the one nobody remembers to update.
    ///
    /// # Errors
    ///
    /// [`TransportRefusal::MotionNotPermitted`] carrying the arm gate's reason.
    pub fn admits(
        &self,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
    ) -> Result<(), TransportRefusal> {
        match safety.evaluate_arm(cycle) {
            // ⚠ `PermittedWithResiduals` is never an empty list on this machine, and the
            // caller is required to be displaying it. Transport does not re-check that —
            // it is the supervisor's job — but it is why this returns `Ok` rather than
            // anything that reads as "safe".
            ArmVerdict::PermittedWithResiduals { .. } => Ok(()),
            ArmVerdict::Refused { reason } => Err(TransportRefusal::MotionNotPermitted(reason)),
        }
    }

    /// Apply a transport command, or refuse it with a reason.
    ///
    /// `head_parked` is the caller's statement that every nozzle is retracted clear of the
    /// board. It is a parameter rather than state held here because the gantry is not this
    /// module's to track, and taking it as an argument makes it impossible to move a board
    /// without someone having answered the question.
    ///
    /// # Errors
    ///
    /// A [`TransportRefusal`] naming the first condition that blocked the command. State
    /// is left untouched on refusal — a refused command is not a partial one.
    pub fn command(
        &mut self,
        command: TransportCommand,
        safety: &SafetySnapshot,
        cycle: CycleStamp,
        head_parked: bool,
    ) -> Result<(), TransportRefusal> {
        // A stop is never refused, not for safety state, not for a head that is down.
        // Refusing a stop is how a machine ends up running because a precondition failed.
        if command == TransportCommand::StopAll {
            self.motion = PerSection::uniform(RailMotion::Stopped);
            return Ok(());
        }

        self.admits(safety, cycle)?;
        if !head_parked {
            return Err(TransportRefusal::HeadNotParked);
        }

        match command {
            TransportCommand::StopAll => unreachable!("handled above"),
            TransportCommand::LoadBoard => {
                if self.position != BoardPosition::None {
                    return Err(TransportRefusal::SectionOccupied(RailSection::Placement));
                }
                if self.sensor(RailSection::Placement).is_occupied() {
                    return Err(TransportRefusal::SectionOccupied(RailSection::Placement));
                }
                self.position = BoardPosition::Entering;
                self.motion.set(RailSection::Infeed, RailMotion::Forward);
                self.motion.set(RailSection::Placement, RailMotion::Forward);
                Ok(())
            }
            TransportCommand::DeclareInPlace => {
                if !matches!(
                    self.position,
                    BoardPosition::Entering | BoardPosition::InPlacementSection
                ) {
                    return Err(TransportRefusal::NoBoard);
                }
                self.position = BoardPosition::InPlace;
                self.motion = PerSection::uniform(RailMotion::Stopped);
                Ok(())
            }
            TransportCommand::UnloadBoard => {
                if self.position == BoardPosition::None {
                    return Err(TransportRefusal::NoBoard);
                }
                if self.position == BoardPosition::Entering {
                    return Err(TransportRefusal::PlacementInProgress);
                }
                if !self.inline.downstream_ready {
                    return Err(TransportRefusal::DownstreamNotReady);
                }
                self.position = BoardPosition::Leaving;
                self.motion.set(RailSection::Placement, RailMotion::Forward);
                self.motion.set(RailSection::Outfeed, RailMotion::Forward);
                Ok(())
            }
            TransportCommand::Jog(section, motion) => {
                if self.position == BoardPosition::InPlace && section == RailSection::Placement {
                    return Err(TransportRefusal::PlacementInProgress);
                }
                self.motion.set(section, motion);
                Ok(())
            }
        }
    }

    /// Note that the board has cleared the outfeed and the machine is empty again.
    ///
    /// Requires a positive [`SensorReading::Clear`] on the outfeed when one is fitted: on
    /// a machine that can see, "the board has gone" is a measurement. Where no sensor is
    /// fitted this is the caller's assertion, and [`TransportGap::NoSensor`] says so.
    ///
    /// # Errors
    ///
    /// [`TransportRefusal::SectionOccupied`] if the outfeed sensor still sees the board.
    pub fn note_board_cleared(&mut self) -> Result<(), TransportRefusal> {
        if self.sensor(RailSection::Outfeed).is_occupied() {
            return Err(TransportRefusal::SectionOccupied(RailSection::Outfeed));
        }
        self.position = BoardPosition::None;
        self.motion = PerSection::uniform(RailMotion::Stopped);
        Ok(())
    }

    /// Whether placement may run right now: a board declared in place and no rail moving.
    #[must_use]
    pub fn ready_for_placement(&self) -> bool {
        self.position == BoardPosition::InPlace
            && self.motion.all().iter().all(|m| *m == RailMotion::Stopped)
    }
}

impl Default for Conveyor {
    fn default() -> Self {
        Self::as_built()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::safety_state::SafetySnapshot;

    const CYCLE: CycleStamp = CycleStamp(7);

    /// The machine as built, in a cycle where the arm gate permits motion.
    fn armed() -> SafetySnapshot {
        SafetySnapshot::as_built(CYCLE)
    }

    /// A snapshot the arm gate refuses: the E-stop is latched.
    fn estopped() -> SafetySnapshot {
        let mut s = SafetySnapshot::as_built(CYCLE);
        s.state = crate::safety_state::SafetyState::HardwareEstopAsserted;
        s
    }

    #[test]
    fn a_section_with_no_sensor_reports_neither_occupied_nor_clear() {
        let c = Conveyor::as_built();
        for section in RailSection::ALL {
            let r = c.sensor(section);
            assert!(!r.is_occupied(), "{section:?} must not claim a board it cannot see");
            assert!(!r.is_clear(), "{section:?} must not claim emptiness it cannot see");
            assert!(!r.is_observable());
        }
        assert!(!c.is_position_observed());
    }

    #[test]
    fn the_as_built_machine_lists_every_gap_it_has() {
        let gaps = Conveyor::as_built().gaps();
        assert_eq!(
            gaps,
            vec![
                TransportGap::NoSensor(RailSection::Infeed),
                TransportGap::NoSensor(RailSection::Placement),
                TransportGap::NoSensor(RailSection::Outfeed),
                TransportGap::ClampNotMapped,
                TransportGap::NoWidthAdjustment,
            ]
        );
        // ⚠ The clamp gap must describe the consequence, not just the wiring.
        assert!(TransportGap::ClampNotMapped.describe().contains("not confirmed by the machine"));
    }

    #[test]
    fn mapping_a_sensor_removes_exactly_its_own_gap() {
        let mut c = Conveyor::as_built();
        c.observe(RailSection::Placement, SensorReading::Clear);
        let gaps = c.gaps();
        assert!(!gaps.contains(&TransportGap::NoSensor(RailSection::Placement)));
        assert!(gaps.contains(&TransportGap::NoSensor(RailSection::Infeed)));
        assert!(gaps.contains(&TransportGap::ClampNotMapped), "one sensor is not a clamp");
    }

    #[test]
    fn the_conveyor_will_not_run_when_the_arm_gate_refuses() {
        let mut c = Conveyor::as_built();
        let refusal = c.command(TransportCommand::LoadBoard, &estopped(), CYCLE, true).unwrap_err();
        assert_eq!(refusal, TransportRefusal::MotionNotPermitted(ArmRefusal::EstopAsserted));
        // ⚠ A latched E-stop is filed as the E-stop fault, not as a transport complaint.
        assert_eq!(refusal.fault(), FaultCode::HardwareEstop);
        assert_eq!(c.position(), BoardPosition::None, "a refused command changes nothing");
        assert_eq!(c.motion(RailSection::Infeed), RailMotion::Stopped);
    }

    #[test]
    fn a_stale_snapshot_does_not_authorise_a_rail() {
        let mut c = Conveyor::as_built();
        let refusal =
            c.command(TransportCommand::LoadBoard, &armed(), CYCLE.next(), true).unwrap_err();
        assert_eq!(refusal, TransportRefusal::MotionNotPermitted(ArmRefusal::StaleSnapshot));
    }

    #[test]
    fn a_board_never_moves_under_a_head_that_is_down() {
        let mut c = Conveyor::as_built();
        let refusal = c.command(TransportCommand::LoadBoard, &armed(), CYCLE, false).unwrap_err();
        assert_eq!(refusal, TransportRefusal::HeadNotParked);
        assert_eq!(c.position(), BoardPosition::None);
    }

    #[test]
    fn a_stop_is_never_refused() {
        let mut c = Conveyor::as_built();
        c.command(TransportCommand::LoadBoard, &armed(), CYCLE, true).expect("loads");
        assert_eq!(c.motion(RailSection::Infeed), RailMotion::Forward);
        // E-stop latched, head down, snapshot stale: a stop still stops.
        c.command(TransportCommand::StopAll, &estopped(), CYCLE.next(), false)
            .expect("a stop is never refused");
        for section in RailSection::ALL {
            assert_eq!(c.motion(section), RailMotion::Stopped);
        }
    }

    #[test]
    fn a_full_board_cycle_runs_and_the_line_signals_follow_it() {
        let mut c = Conveyor::as_built();
        let safety = armed();
        assert_eq!(
            c.outputs(),
            InlineOutputs { ready_to_receive: true, board_available: false },
            "an empty, stopped machine is ready to receive"
        );

        c.command(TransportCommand::LoadBoard, &safety, CYCLE, true).expect("loads");
        assert_eq!(c.position(), BoardPosition::Entering);
        assert!(!c.outputs().ready_to_receive, "a machine drawing a board in is not ready");
        assert!(!c.ready_for_placement());

        c.command(TransportCommand::DeclareInPlace, &safety, CYCLE, true).expect("declares");
        assert!(c.ready_for_placement(), "board held and nothing moving");
        assert_eq!(c.motion(RailSection::Placement), RailMotion::Stopped);

        // Downstream has not said it is ready, so the board stays put.
        let refusal = c.command(TransportCommand::UnloadBoard, &safety, CYCLE, true).unwrap_err();
        assert_eq!(refusal, TransportRefusal::DownstreamNotReady);
        assert_eq!(c.position(), BoardPosition::InPlace);

        c.observe_inline(InlineSignals { upstream_board_available: true, downstream_ready: true });
        c.command(TransportCommand::UnloadBoard, &safety, CYCLE, true).expect("unloads");
        assert_eq!(c.position(), BoardPosition::Leaving);
        assert!(c.outputs().board_available);

        c.note_board_cleared().expect("clears");
        assert_eq!(c.position(), BoardPosition::None);
        assert!(c.outputs().ready_to_receive);
    }

    #[test]
    fn a_second_board_cannot_be_loaded_onto_the_first() {
        let mut c = Conveyor::as_built();
        let safety = armed();
        c.command(TransportCommand::LoadBoard, &safety, CYCLE, true).expect("loads");
        let refusal = c.command(TransportCommand::LoadBoard, &safety, CYCLE, true).unwrap_err();
        assert_eq!(refusal, TransportRefusal::SectionOccupied(RailSection::Placement));
        assert_eq!(refusal.fault(), FaultCode::BoardTransportRefused);
    }

    #[test]
    fn a_sensor_that_still_sees_the_board_refuses_to_call_the_machine_empty() {
        let mut c = Conveyor::as_built();
        let safety = armed();
        c.observe(RailSection::Outfeed, SensorReading::Occupied);
        c.command(TransportCommand::LoadBoard, &safety, CYCLE, true).expect("loads");
        c.command(TransportCommand::DeclareInPlace, &safety, CYCLE, true).expect("declares");
        c.observe_inline(InlineSignals { upstream_board_available: false, downstream_ready: true });
        c.command(TransportCommand::UnloadBoard, &safety, CYCLE, true).expect("unloads");
        let refusal = c.note_board_cleared().unwrap_err();
        assert_eq!(refusal, TransportRefusal::SectionOccupied(RailSection::Outfeed));
        assert_eq!(c.position(), BoardPosition::Leaving, "the board is still there");
    }

    #[test]
    fn the_placement_rail_cannot_be_jogged_out_from_under_a_held_board() {
        let mut c = Conveyor::as_built();
        let safety = armed();
        c.command(TransportCommand::LoadBoard, &safety, CYCLE, true).expect("loads");
        c.command(TransportCommand::DeclareInPlace, &safety, CYCLE, true).expect("declares");
        let refusal = c
            .command(
                TransportCommand::Jog(RailSection::Placement, RailMotion::Forward),
                &safety,
                CYCLE,
                true,
            )
            .unwrap_err();
        assert_eq!(refusal, TransportRefusal::PlacementInProgress);
        // The other two sections are still hand-testable, as the vendor UI allows.
        c.command(
            TransportCommand::Jog(RailSection::Infeed, RailMotion::Reverse),
            &safety,
            CYCLE,
            true,
        )
        .expect("infeed jogs");
        assert_eq!(c.motion(RailSection::Infeed), RailMotion::Reverse);
    }

    #[test]
    fn declaring_a_board_in_place_without_one_is_refused() {
        let mut c = Conveyor::as_built();
        let refusal =
            c.command(TransportCommand::DeclareInPlace, &armed(), CYCLE, true).unwrap_err();
        assert_eq!(refusal, TransportRefusal::NoBoard);
    }

    #[test]
    fn sections_run_in_board_travel_order() {
        assert_eq!(RailSection::Infeed.downstream(), Some(RailSection::Placement));
        assert_eq!(RailSection::Placement.downstream(), Some(RailSection::Outfeed));
        assert_eq!(RailSection::Outfeed.downstream(), None);
        assert_eq!(RailSection::Placement.legacy_label(), "贴片段传板");
    }

    #[test]
    fn the_tower_never_shows_green_and_red_together() {
        for tower in [
            SignalTower::running(),
            SignalTower::waiting(),
            SignalTower::faulted(),
            SignalTower::dark(),
        ] {
            let green_lit = tower.green != Lamp::Off;
            let red_lit = tower.red != Lamp::Off;
            assert!(!(green_lit && red_lit), "contradictory tower: {tower:?}");
        }
        // ⚠ A faulted machine flashes rather than sitting steady red, so nobody reads a
        // lit lamp as "powered down and safe to reach into".
        assert_eq!(SignalTower::faulted().red, Lamp::Flashing);
    }

    #[test]
    fn every_sequencing_refusal_is_one_fault_code_and_safety_is_not() {
        for refusal in [
            TransportRefusal::HeadNotParked,
            TransportRefusal::SectionOccupied(RailSection::Infeed),
            TransportRefusal::DownstreamNotReady,
            TransportRefusal::NoBoard,
            TransportRefusal::PlacementInProgress,
        ] {
            assert_eq!(refusal.fault(), FaultCode::BoardTransportRefused, "{refusal:?}");
        }
        assert_eq!(
            TransportRefusal::MotionNotPermitted(ArmRefusal::EstopAsserted).fault(),
            FaultCode::HardwareEstop,
            "a safety refusal must not be filed as a sequencing mistake"
        );
        assert_eq!(
            TransportRefusal::MotionNotPermitted(ArmRefusal::LinkLost).fault(),
            FaultCode::LinkTimeout
        );
    }
}
