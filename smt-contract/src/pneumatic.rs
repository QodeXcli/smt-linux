//! Pneumatic domain: solenoid valves, vacuum sensing, and the pick/place interlock.
//!
//! `fault.rs` has always been able to raise [`crate::fault::FaultCode::VacuumDrop`],
//! but nothing in the contract layer described what vacuum *is* on this machine, so
//! the fault had no domain behind it. This module is that domain.
//!
//! # What the hardware actually is
//!
//! - Two HIGHEND H1O3-DM 24 VDC solenoid valves, driven by relay outputs on the
//!   STM32F407 board and commanded over the legacy protocol with `CMD_VALVE_CTRL`
//!   (`0x30`), sub-ID `0x01` = vacuum pick, `0x02` = purge blow.
//! - One vacuum pressure sensor read through an STM32 ADC channel and reported in the
//!   `CMD_GET_STATUS` (`0x01`) response. The legacy machine's tuned thresholds live in
//!   `gdsj.txt`: nominal **156** counts, trip below **150** counts after the pick delay.
//! - Per-package pick delays from `fzku.txt`: 300 ms for chip packages, 1500 ms for
//!   ICs, with the report's prose giving a 200 ms / 500–1500 ms range.
//! - Purge blow pulse of 80–200 ms after placement.
//!
//! # ⚠ Safety-relevant module — standing residual
//!
//! The vacuum interlock is the only thing that detects a dropped component, and it is
//! **entirely software-mediated**: sensor → MCU ADC → serial frame → host → decision →
//! serial frame → MCU → valve. The fitted E-stop removes motor power, but nothing here
//! can trigger it and nothing here can read it (see [`crate::safety_state`]). A dropped
//! IC therefore stops the machine only if the host, the link and the firmware are all
//! healthy, or if a person presses the button. Treat every
//! `InterlockVerdict::Trip` here as "please stop", never as "has stopped".
//!
//! There is also **no feedback on the valves themselves** — they are open-loop relay
//! outputs. [`ValveBank`] tracks what was *commanded*; it cannot know what the valve
//! actually did. A stuck-open purge valve is undetectable except indirectly, by the
//! vacuum sensor failing to reach seating pressure.
//!
//! # Unconfirmed assumption, flagged rather than buried
//!
//! The legacy report states the trip direction ("drops below 150") but never states
//! the sensor polarity, i.e. whether a *higher* ADC count means *more* vacuum. This
//! module assumes higher count = better seal, because that is the only reading under
//! which "drops below 150" describes losing a part. [`VacuumPolarity`] makes the
//! assumption explicit and reversible; confirm it against the live machine before
//! this code drives real hardware, by logging counts with and without a part seated.

use crate::fault::FaultCode;
use crate::physical_parameter::{
    ParameterError, ParameterSource, PhysicalParameter, Unit, ValidationState,
};
use crate::time::{CycleStamp, DurationNs, TimePoint};
use serde::{Deserialize, Serialize};

/// Which solenoid valve. The discriminants match the legacy protocol's `CMD_VALVE_CTRL`
/// sub-ID byte so the transport layer needs no translation table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum ValveId {
    /// Vacuum pick valve, legacy sub-ID `0x01`.
    VacuumPick,
    /// Purge blow valve, legacy sub-ID `0x02`.
    PurgeBlow,
}

impl ValveId {
    /// The legacy protocol sub-ID byte for this valve.
    #[must_use]
    pub const fn legacy_sub_id(self) -> u8 {
        match self {
            ValveId::VacuumPick => 0x01,
            ValveId::PurgeBlow => 0x02,
        }
    }
}

/// Commanded valve position. There is no `Unknown` variant: this type describes what
/// the host asked for, and the host always knows what it asked for. What the valve
/// actually did is not observable — see the module docs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ValveCommand {
    /// Coil energised: valve open.
    Energise,
    /// Coil de-energised: valve closed (spring return).
    DeEnergise,
}

/// Why a valve command was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ValveRefusal {
    /// Energising this valve would leave both vacuum and purge open at once. Blowing
    /// into the vacuum circuit at best wastes air and at worst pushes a held part off
    /// the nozzle at an uncontrolled moment.
    WouldViolateMutualExclusion,
    /// The purge pulse duration is outside the qualified 80–200 ms window.
    PurgeDurationOutOfRange {
        /// The rejected duration, in milliseconds.
        requested_ms: u64,
    },
}

/// Qualified purge-pulse window, from the legacy machine's tuning (80–200 ms).
pub const PURGE_MIN_MS: u64 = 80;
/// Upper bound of the qualified purge-pulse window.
pub const PURGE_MAX_MS: u64 = 200;

/// The two valves, with the mutual-exclusion interlock enforced by construction.
///
/// Mutual exclusion is a *contract*, not a convention: there is no way to obtain a
/// `ValveBank` in which both valves are energised, because the only mutator refuses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ValveBank {
    vacuum: ValveCommand,
    purge: ValveCommand,
}

impl Default for ValveBank {
    fn default() -> Self {
        ValveBank::all_closed()
    }
}

impl ValveBank {
    /// Both valves de-energised. The state the machine must be left in on any stop.
    #[must_use]
    pub const fn all_closed() -> Self {
        ValveBank { vacuum: ValveCommand::DeEnergise, purge: ValveCommand::DeEnergise }
    }

    /// Current commanded state of one valve.
    #[must_use]
    pub const fn commanded(&self, valve: ValveId) -> ValveCommand {
        match valve {
            ValveId::VacuumPick => self.vacuum,
            ValveId::PurgeBlow => self.purge,
        }
    }

    /// Apply a command, refusing anything that would violate mutual exclusion.
    ///
    /// # Errors
    /// [`ValveRefusal::WouldViolateMutualExclusion`] if this would energise one valve
    /// while the other is already energised.
    pub fn command(&self, valve: ValveId, cmd: ValveCommand) -> Result<ValveBank, ValveRefusal> {
        let next = match (valve, cmd) {
            (ValveId::VacuumPick, ValveCommand::Energise) => {
                if self.purge == ValveCommand::Energise {
                    return Err(ValveRefusal::WouldViolateMutualExclusion);
                }
                ValveBank { vacuum: ValveCommand::Energise, purge: self.purge }
            }
            (ValveId::PurgeBlow, ValveCommand::Energise) => {
                if self.vacuum == ValveCommand::Energise {
                    return Err(ValveRefusal::WouldViolateMutualExclusion);
                }
                ValveBank { vacuum: self.vacuum, purge: ValveCommand::Energise }
            }
            (ValveId::VacuumPick, ValveCommand::DeEnergise) => {
                ValveBank { vacuum: ValveCommand::DeEnergise, purge: self.purge }
            }
            (ValveId::PurgeBlow, ValveCommand::DeEnergise) => {
                ValveBank { vacuum: self.vacuum, purge: ValveCommand::DeEnergise }
            }
        };
        Ok(next)
    }

    /// Validate a purge pulse against the qualified window.
    ///
    /// # Errors
    /// [`ValveRefusal::PurgeDurationOutOfRange`] outside 80–200 ms.
    pub fn validate_purge(duration: DurationNs) -> Result<DurationNs, ValveRefusal> {
        let ms = duration.as_millis();
        if (PURGE_MIN_MS..=PURGE_MAX_MS).contains(&ms) {
            Ok(duration)
        } else {
            Err(ValveRefusal::PurgeDurationOutOfRange { requested_ms: ms })
        }
    }
}

/// Direction of the vacuum sensor's response.
///
/// See the module docs: the legacy report fixes the trip *value* but not the
/// *polarity*. This enum keeps the assumption visible and swappable in one place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum VacuumPolarity {
    /// Higher ADC count means stronger vacuum / better seal. **Assumed default** —
    /// the only reading consistent with `gdsj.txt`'s "drops below 150" wording.
    HigherCountIsMoreVacuum,
    /// Lower ADC count means stronger vacuum. Selectable if measurement contradicts
    /// the assumption above.
    LowerCountIsMoreVacuum,
}

/// A single reading of the vacuum sensor.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct VacuumReading {
    /// Raw ADC counts, as reported by `CMD_GET_STATUS`. Not converted to pressure:
    /// no counts-to-kPa calibration exists for this sensor, and inventing one would
    /// be fabricating physical truth (Axiom A6).
    pub adc: i64,
    /// Host monotonic time at which the frame carrying this reading was received.
    /// Note this is *receive* time, not sample time — the MCU does not timestamp its
    /// ADC samples, so there is an unmeasured sampling-to-receipt latency in here.
    pub received_at: TimePoint,
    /// The supervisory cycle this reading belongs to.
    pub cycle: CycleStamp,
}

/// The ADC range of the STM32F407's 12-bit ADC. Readings outside this are not
/// "extreme vacuum", they are a broken sensor or a corrupt frame.
pub const ADC_MIN: i64 = 0;
/// Upper bound of the 12-bit ADC range.
pub const ADC_MAX: i64 = 4095;

/// Legacy `gdsj.txt` nominal seated value, in ADC counts.
pub const LEGACY_SEATED_ADC: i64 = 156;
/// Legacy `gdsj.txt` trip value, in ADC counts.
pub const LEGACY_TRIP_ADC: i64 = 150;

/// The vacuum acquisition/loss thresholds, with hysteresis.
///
/// The legacy machine's two numbers (156 nominal, 150 trip) are a hysteresis band,
/// not a single setpoint, and modelling them as one setpoint would make the interlock
/// chatter at the boundary while carrying a part.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VacuumThresholds {
    /// Count at or beyond which a part is considered seated (legacy: 156).
    pub seated: PhysicalParameter<i64>,
    /// Count beyond which a seated part is considered lost (legacy: 150).
    pub trip: PhysicalParameter<i64>,
    /// Sensor response direction.
    pub polarity: VacuumPolarity,
}

impl VacuumThresholds {
    /// The thresholds as migrated from the legacy machine's `gdsj.txt`.
    ///
    /// Both parameters are tagged [`ParameterSource::MigratedLegacyCalibration`] and
    /// [`ValidationState::Unvalidated`]: these numbers worked on the legacy firmware,
    /// but they have not been re-verified against this software's sampling path, which
    /// has different latency. Uncertainty is 1 count — the quantisation of the reading
    /// itself, which is the smallest honest claim available.
    ///
    /// # Errors
    /// Only if the compile-time constants above are edited into an invalid envelope.
    pub fn from_legacy() -> Result<Self, ParameterError> {
        let mk = |v: i64, field: &str| {
            PhysicalParameter::new(
                v,
                Unit::AdcCount,
                ADC_MIN,
                ADC_MAX,
                1,
                ParameterSource::MigratedLegacyCalibration { legacy_field: field.to_owned() },
                ValidationState::Unvalidated,
            )
        };
        Ok(VacuumThresholds {
            seated: mk(LEGACY_SEATED_ADC, "gdsj.txt:threshold_seated")?,
            trip: mk(LEGACY_TRIP_ADC, "gdsj.txt:threshold_trip")?,
            polarity: VacuumPolarity::HigherCountIsMoreVacuum,
        })
    }

    /// Whether `reading` indicates a part is seated.
    #[must_use]
    pub fn indicates_seated(&self, reading: &VacuumReading) -> bool {
        match self.polarity {
            VacuumPolarity::HigherCountIsMoreVacuum => reading.adc >= self.seated.value(),
            VacuumPolarity::LowerCountIsMoreVacuum => reading.adc <= self.seated.value(),
        }
    }

    /// Whether `reading` indicates a seated part has been lost.
    #[must_use]
    pub fn indicates_loss(&self, reading: &VacuumReading) -> bool {
        match self.polarity {
            VacuumPolarity::HigherCountIsMoreVacuum => reading.adc < self.trip.value(),
            VacuumPolarity::LowerCountIsMoreVacuum => reading.adc > self.trip.value(),
        }
    }

    /// Whether the reading is physically possible at all.
    #[must_use]
    pub fn is_plausible(&self, reading: &VacuumReading) -> bool {
        (ADC_MIN..=ADC_MAX).contains(&reading.adc)
    }
}

/// Which nozzle is fitted. The legacy machine's calibration files key off these
/// numbers (`pbsj.txt` / `xzsj.txt` nozzle 501 / 503 / 505).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct NozzleId(pub u16);

impl NozzleId {
    /// Nozzle 501, legacy Z baseline -24.4 mm.
    pub const N501: NozzleId = NozzleId(501);
    /// Nozzle 503, legacy Z baseline -24.0 mm.
    pub const N503: NozzleId = NozzleId(503);
    /// Nozzle 505, legacy Z baseline -24.5 mm.
    pub const N505: NozzleId = NozzleId(505);
    /// The nozzles the legacy calibration files describe.
    pub const KNOWN: [NozzleId; 3] = [NozzleId::N501, NozzleId::N503, NozzleId::N505];
}

/// Where a pick/place operation currently is. The interlock's expectations differ at
/// each stage, which is why a single "vacuum ok?" boolean was never sufficient.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PickPhase {
    /// Nothing held, no valve energised. Vacuum readings are ignored.
    Idle,
    /// Vacuum commanded on, nozzle at the part, waiting out the package's settle
    /// delay. Vacuum is *expected* to be climbing but not yet required to be seated.
    Settling {
        /// When the vacuum valve was energised.
        vacuum_on_at: TimePoint,
        /// The package's required settle delay (`fzku.txt` pick delay).
        settle: DurationNs,
    },
    /// Settle delay elapsed; this is the moment the part must be proven seated.
    Verifying {
        /// When the vacuum valve was energised.
        vacuum_on_at: TimePoint,
    },
    /// A part is held and the gantry is moving. Loss of vacuum here means a component
    /// has been dropped somewhere over the board.
    Carrying,
    /// Vacuum released, purge pulse commanded. Vacuum is expected to collapse; a
    /// still-high reading means the part did not release.
    Releasing {
        /// When the purge valve was energised.
        purge_on_at: TimePoint,
    },
}

/// What the interlock decided about one reading.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum InterlockVerdict {
    /// Nothing to do; state is as expected for the current phase.
    Nominal,
    /// The part is confirmed seated. Only produced from [`PickPhase::Verifying`].
    Seated,
    /// Raise this fault. **Requesting a stop is not performing one** — see module docs.
    Trip {
        /// The fault to report to the fault engine, which alone decides severity.
        code: FaultCode,
        /// Operator-facing explanation.
        detail: &'static str,
    },
}

/// The vacuum interlock: the pure decision function that turns a reading plus a phase
/// into a verdict.
///
/// It deliberately does not own the fault engine, the valves, or the clock. It is a
/// function of its inputs so that it can be exhaustively tested and so that no I/O
/// creeps into the contract crate (Axiom A0/A8).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VacuumInterlock {
    /// Thresholds in force.
    pub thresholds: VacuumThresholds,
    /// How long after the settle delay the part must appear seated before the attempt
    /// is declared failed. Distinct from the settle delay: the settle delay is how long
    /// we *wait*, this is how long we then *keep trying* before giving up.
    pub acquisition_grace: DurationNs,
}

impl VacuumInterlock {
    /// Evaluate one reading in one phase.
    ///
    /// # ⚠ Safety-relevant path
    /// A [`InterlockVerdict::Trip`] must be handed to the fault engine, which applies
    /// [`crate::fault::FaultPolicy`]. This function does not and must not decide
    /// severity (Axiom A2). The resulting stop is software-mediated and will not occur if
    /// the host, link or firmware has failed; the E-stop is the only stop that survives
    /// that, and it cuts motor power rather than releasing a vacuum.
    #[must_use]
    pub fn evaluate(&self, phase: PickPhase, reading: &VacuumReading) -> InterlockVerdict {
        if !self.thresholds.is_plausible(reading) {
            return InterlockVerdict::Trip {
                code: FaultCode::VacuumSensorImplausible,
                detail: "vacuum ADC reading outside the 12-bit sensor range: \
                         broken sensor, unpowered sensor, or corrupt frame",
            };
        }

        match phase {
            PickPhase::Idle => InterlockVerdict::Nominal,

            PickPhase::Settling { vacuum_on_at, settle } => {
                // Still inside the package's settle window: a not-yet-seated reading is
                // expected, not a fault. Only an outright sensor failure trips here,
                // and that was handled above.
                let elapsed = reading.received_at.duration_since(vacuum_on_at);
                if elapsed < settle {
                    InterlockVerdict::Nominal
                } else if self.thresholds.indicates_seated(reading) {
                    InterlockVerdict::Seated
                } else {
                    InterlockVerdict::Nominal
                }
            }

            PickPhase::Verifying { vacuum_on_at } => {
                if self.thresholds.indicates_seated(reading) {
                    return InterlockVerdict::Seated;
                }
                let elapsed = reading.received_at.duration_since(vacuum_on_at);
                if elapsed > self.acquisition_grace {
                    InterlockVerdict::Trip {
                        code: FaultCode::VacuumNeverAchieved,
                        detail: "vacuum never reached seating threshold within the \
                                 acquisition grace period: empty feeder pocket, wrong \
                                 nozzle for the package, blocked nozzle, or Z pick \
                                 height mis-calibrated",
                    }
                } else {
                    InterlockVerdict::Nominal
                }
            }

            PickPhase::Carrying => {
                if self.thresholds.indicates_loss(reading) {
                    InterlockVerdict::Trip {
                        code: FaultCode::VacuumDrop,
                        detail: "vacuum lost while carrying: a component has been \
                                 dropped and its location on the board is unknown",
                    }
                } else {
                    InterlockVerdict::Nominal
                }
            }

            PickPhase::Releasing { purge_on_at } => {
                // After a purge pulse the reading must collapse. If it still reads
                // seated once a full maximum-length purge has elapsed, the part is
                // stuck to the nozzle and the next pick would place two parts at once.
                let elapsed = reading.received_at.duration_since(purge_on_at);
                if elapsed >= DurationNs::from_millis(PURGE_MAX_MS)
                    && self.thresholds.indicates_seated(reading)
                {
                    InterlockVerdict::Trip {
                        code: FaultCode::ComponentNotReleased,
                        detail: "vacuum still reads seated after a full purge pulse: \
                                 component stuck to the nozzle",
                    }
                } else {
                    InterlockVerdict::Nominal
                }
            }
        }
    }
}

/// Which head (nozzle) a pneumatic command applies to.
///
/// The machine's control board carries `Z1..Z12` head connectors and twelve-way `吸气`
/// (suction) and `吹气` (blow) solenoid headers, with eight heads currently populated —
/// so a head index is a first-class part of every valve command, not an afterthought.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct HeadId(pub u8);

/// Why a per-head pneumatic command was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PneumaticError {
    /// The head index is outside the configured bank.
    UnknownHead {
        /// The rejected head.
        head: HeadId,
        /// How many heads the bank has.
        heads: usize,
    },
    /// The underlying single-head interlock refused the command.
    Refused(ValveRefusal),
}

/// The machine's pneumatics: one independent [`ValveBank`] per head.
///
/// # Why this is a composition, not a replacement
///
/// [`ValveBank`] models a **vacuum/purge pair with mutual exclusion**, which is exactly
/// one head's pneumatics. What was wrong was not the type but its *use*: a single
/// `ValveBank` was standing in for the whole machine, making mutual exclusion look
/// machine-wide. It is not. Two heads may legitimately be in opposite states at the same
/// instant — one holding a part under vacuum while another blows one off. Composing N
/// banks keeps the per-head invariant enforced by construction while allowing the
/// per-head independence the hardware actually has.
///
/// # ⚠ Open: vacuum sensing is not known to be per-head
///
/// The firmware exposes a single vacuum ADC reading, and the legacy tuning
/// (`gdsj.txt`, seated/trip 156/150) is likewise a single pair of thresholds. If the
/// machine has **one** vacuum sensor rather than one per head, then
/// [`VacuumInterlock`] can only prove *some* nozzle is seated, never *which* — and a
/// multi-head pick could not verify each part individually. This is unresolved and is
/// recorded in `docs/SAFETY-RESIDUALS.md`; nothing here should be read as claiming
/// per-head seating verification exists.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PneumaticBank<const N: usize> {
    heads: [ValveBank; N],
}

impl<const N: usize> Default for PneumaticBank<N> {
    fn default() -> Self {
        Self::all_closed()
    }
}

impl<const N: usize> PneumaticBank<N> {
    /// Every head with both valves de-energised: the safe resting state.
    #[must_use]
    pub const fn all_closed() -> Self {
        PneumaticBank { heads: [ValveBank::all_closed(); N] }
    }

    /// How many heads this bank covers.
    #[must_use]
    pub const fn heads(&self) -> usize {
        N
    }

    /// One head's valve state.
    ///
    /// # Errors
    /// [`PneumaticError::UnknownHead`] if the index is outside the bank.
    pub fn head(&self, head: HeadId) -> Result<&ValveBank, PneumaticError> {
        self.heads.get(head.0 as usize).ok_or(PneumaticError::UnknownHead { head, heads: N })
    }

    /// Command one head's valve, returning the updated bank.
    ///
    /// The per-head mutual exclusion is enforced by [`ValveBank::command`], so a command
    /// that would open vacuum and purge together on the *same* head is refused. Other
    /// heads are untouched.
    ///
    /// # ⚠ Safety-relevant path
    /// Energising a valve is a physical action with no hardware interlock behind it:
    /// no valve is de-energised by the E-stop's power cut, so a stuck or mis-commanded
    /// valve is undone only by software that is still working.
    ///
    /// # Errors
    /// [`PneumaticError::UnknownHead`] for a bad index, or
    /// [`PneumaticError::Refused`] carrying the single-head refusal.
    pub fn command(
        &self,
        head: HeadId,
        valve: ValveId,
        cmd: ValveCommand,
    ) -> Result<Self, PneumaticError> {
        let idx = head.0 as usize;
        let current = self.heads.get(idx).ok_or(PneumaticError::UnknownHead { head, heads: N })?;
        let updated = current.command(valve, cmd).map_err(PneumaticError::Refused)?;
        let mut next = *self;
        *next.heads.get_mut(idx).ok_or(PneumaticError::UnknownHead { head, heads: N })? = updated;
        Ok(next)
    }

    /// Every head whose vacuum valve is currently energised.
    pub fn heads_holding_vacuum(&self) -> impl Iterator<Item = HeadId> + '_ {
        self.heads.iter().enumerate().filter_map(|(i, b)| {
            (b.commanded(ValveId::VacuumPick) == ValveCommand::Energise).then_some(HeadId(i as u8))
        })
    }

    /// De-energise every valve on every head. The state a stop must reach.
    #[must_use]
    pub const fn close_all(&self) -> Self {
        Self::all_closed()
    }
}

/// One reading from the machine's **shared** vacuum switch.
///
/// The fitted sensor is an **SMC ZSE30A-01-N-L**: a digital vacuum switch with an NPN
/// open-collector output. Two consequences follow, and both are why this type is a
/// `bool` rather than a number:
///
/// * **The threshold lives in the sensor, not in software.** Setpoint and hysteresis are
///   configured on the device's own display. The legacy `gdsj.txt` counts (156/150,
///   modelled by [`VacuumThresholds`]) described an ADC the old controller never even
///   read; they are historical and do not configure this part.
/// * **There is no analog value to reason about.** The firmware reads one digital line.
///   Inventing a pressure from it would be fabricating physical truth (Axiom A6).
///
/// Electrical polarity (NPN = active-low, needs a pull-up) is a board concern and is
/// documented at the HAL, not here: by the time a reading reaches the contract it has
/// already been normalised to "vacuum achieved: yes/no".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct VacuumSwitchReading {
    /// `true` when the switch reports vacuum at or beyond its configured setpoint.
    pub asserted: bool,
    /// Host monotonic time the reading was received. Receive time, not sample time.
    pub received_at: TimePoint,
    /// The supervisory cycle this reading belongs to.
    pub cycle: CycleStamp,
}

/// How many nozzles were drawing vacuum when a reading was taken.
///
/// This is not bookkeeping — it decides what the shared switch is *allowed to conclude*.
/// One sensor on one manifold cannot attribute vacuum to a particular nozzle, so the
/// caller must state the breadth of the pick and the verdict is scoped accordingly.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PickBreadth {
    /// Exactly one nozzle was picking. The switch speaks for that nozzle.
    SingleHead(HeadId),
    /// Several nozzles were picking together. The switch speaks only for the manifold.
    MultiHead {
        /// How many nozzles.
        heads: u8,
    },
}

/// What the shared switch is entitled to say about a reading.
///
/// # ⚠ Why `SeatedConfirmed` cannot occur on a multi-head pick
///
/// The pump's capacity can absorb the leak of a single small nozzle (an 0402-class tip)
/// that picked nothing, holding total manifold pressure past the setpoint. A shared
/// switch may therefore **fail to deassert at all** while a pad goes empty. That is not
/// "detects the fault but cannot localise it" — it is "can report everything fine while a
/// part is missing". So the multi-head variants below deliberately carry no per-part
/// claim, and [`VacuumSwitch::evaluate`] cannot produce one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum SwitchVerdict {
    /// Nothing to conclude in this phase.
    Nominal,
    /// **Per-part authoritative.** One nozzle was picking and vacuum was achieved.
    SeatedConfirmed {
        /// The nozzle this vouches for.
        head: HeadId,
    },
    /// **Per-part authoritative.** One nozzle was picking and vacuum was not achieved
    /// within its window: that nozzle picked nothing.
    NotSeated {
        /// The nozzle that failed.
        head: HeadId,
    },
    /// Multi-head: vacuum is present on the manifold. This establishes only that *at
    /// least one* nozzle sealed. It is **not** evidence that every nozzle picked — see
    /// the type docs. Per-part truth must come from the bottom camera.
    ManifoldVacuumPresent {
        /// How many nozzles were picking.
        heads: u8,
    },
    /// Multi-head: no vacuum at all. A gross fault — hose off, pump dead, manifold leak.
    /// Valid at any breadth, because total loss cannot be masked.
    GrossVacuumFault {
        /// How many nozzles were picking.
        heads: u8,
    },
    /// Raise this fault. **Requesting a stop is not performing one.**
    Trip {
        /// The fault to report to the fault engine, which alone decides severity.
        code: FaultCode,
        /// Operator-facing explanation.
        detail: &'static str,
    },
}

/// The shared vacuum switch as an interlock: a pure decision function.
///
/// Like [`VacuumInterlock`] it owns no clock, no valves and no fault engine. Unlike it,
/// the input is a digital line rather than an ADC, because that is what the machine now
/// has fitted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct VacuumSwitch {
    /// How long after the settle delay the part must appear seated before the attempt is
    /// declared failed.
    pub acquisition_grace: DurationNs,
}

impl VacuumSwitch {
    /// Evaluate one reading in one phase, at a stated pick breadth.
    ///
    /// # ⚠ Safety-relevant path
    /// A [`SwitchVerdict::Trip`] must be handed to the fault engine, which applies
    /// [`crate::fault::FaultPolicy`]; this function does not decide severity (Axiom A2).
    /// Any resulting stop is software-mediated and will not occur if the host, link or
    /// firmware has failed.
    #[must_use]
    pub fn evaluate(
        &self,
        phase: PickPhase,
        breadth: PickBreadth,
        reading: &VacuumSwitchReading,
    ) -> SwitchVerdict {
        match phase {
            PickPhase::Idle => SwitchVerdict::Nominal,

            PickPhase::Settling { vacuum_on_at, settle } => {
                // Inside the package's settle window a not-yet-asserted switch is
                // expected, not a fault.
                if reading.received_at.duration_since(vacuum_on_at) < settle {
                    SwitchVerdict::Nominal
                } else {
                    self.conclude(breadth, reading.asserted)
                }
            }

            PickPhase::Verifying { vacuum_on_at } => {
                if reading.asserted {
                    self.conclude(breadth, true)
                } else if reading.received_at.duration_since(vacuum_on_at) > self.acquisition_grace
                {
                    match breadth {
                        PickBreadth::SingleHead(head) => SwitchVerdict::NotSeated { head },
                        PickBreadth::MultiHead { heads } => {
                            SwitchVerdict::GrossVacuumFault { heads }
                        }
                    }
                } else {
                    SwitchVerdict::Nominal
                }
            }

            PickPhase::Carrying => {
                if reading.asserted {
                    SwitchVerdict::Nominal
                } else {
                    // Vacuum lost while carrying: a part has been dropped somewhere over
                    // the board. At any breadth this is a real loss, though on a
                    // multi-head carry it does not say which nozzle lost its part.
                    SwitchVerdict::Trip {
                        code: FaultCode::VacuumDrop,
                        detail: "vacuum lost while carrying: a component has been dropped",
                    }
                }
            }

            PickPhase::Releasing { .. } => {
                // Vacuum is expected to collapse. A still-asserted switch means the part
                // did not release.
                if reading.asserted {
                    SwitchVerdict::Trip {
                        code: FaultCode::VacuumDrop,
                        detail: "vacuum still present after release: the part did not let go",
                    }
                } else {
                    SwitchVerdict::Nominal
                }
            }
        }
    }

    /// Turn "the switch is asserted (or not)" into a verdict that never over-claims.
    fn conclude(&self, breadth: PickBreadth, asserted: bool) -> SwitchVerdict {
        match (breadth, asserted) {
            (PickBreadth::SingleHead(head), true) => SwitchVerdict::SeatedConfirmed { head },
            (PickBreadth::SingleHead(head), false) => SwitchVerdict::NotSeated { head },
            (PickBreadth::MultiHead { heads }, true) => {
                SwitchVerdict::ManifoldVacuumPresent { heads }
            }
            (PickBreadth::MultiHead { heads }, false) => SwitchVerdict::GrossVacuumFault { heads },
        }
    }
}

#[cfg(test)]
mod tests {
    // --- Shared digital vacuum switch (SMC ZSE30A) ---

    fn sw_reading(asserted: bool, at_ms: u64) -> VacuumSwitchReading {
        VacuumSwitchReading {
            asserted,
            received_at: TimePoint::from_nanos(at_ms * 1_000_000),
            cycle: CycleStamp(1),
        }
    }

    fn switch() -> VacuumSwitch {
        VacuumSwitch { acquisition_grace: DurationNs::from_millis(50) }
    }

    #[test]
    fn a_multi_head_pick_can_never_be_reported_as_seated() {
        // THE load-bearing invariant. The pump can absorb one small nozzle's leak, so a
        // shared switch may stay asserted while a pad goes empty. No combination of
        // phase and reading may yield a per-part claim at multi-head breadth.
        let sw = switch();
        let breadth = PickBreadth::MultiHead { heads: 8 };
        let phases = [
            PickPhase::Idle,
            PickPhase::Settling {
                vacuum_on_at: TimePoint::from_nanos(0),
                settle: DurationNs::from_millis(10),
            },
            PickPhase::Verifying { vacuum_on_at: TimePoint::from_nanos(0) },
            PickPhase::Carrying,
            PickPhase::Releasing { purge_on_at: TimePoint::from_nanos(0) },
        ];
        for phase in phases {
            for asserted in [true, false] {
                for t in [0_u64, 5, 20, 100, 500] {
                    let v = sw.evaluate(phase, breadth, &sw_reading(asserted, t));
                    assert!(
                        !matches!(
                            v,
                            SwitchVerdict::SeatedConfirmed { .. } | SwitchVerdict::NotSeated { .. }
                        ),
                        "multi-head produced a per-part verdict {v:?} (phase {phase:?}, \
                         asserted {asserted}, t {t})"
                    );
                }
            }
        }
    }

    #[test]
    fn a_single_head_pick_gets_a_per_part_answer() {
        let sw = switch();
        let head = PickBreadth::SingleHead(HeadId(3));
        let verifying = PickPhase::Verifying { vacuum_on_at: TimePoint::from_nanos(0) };

        assert_eq!(
            sw.evaluate(verifying, head, &sw_reading(true, 10)),
            SwitchVerdict::SeatedConfirmed { head: HeadId(3) }
        );
        // Not asserted, and past the acquisition grace: that nozzle picked nothing.
        assert_eq!(
            sw.evaluate(verifying, head, &sw_reading(false, 500)),
            SwitchVerdict::NotSeated { head: HeadId(3) }
        );
        // Not asserted but still inside the grace: not yet a failure.
        assert_eq!(sw.evaluate(verifying, head, &sw_reading(false, 10)), SwitchVerdict::Nominal);
    }

    #[test]
    fn total_vacuum_loss_is_a_gross_fault_at_any_breadth() {
        // A total loss cannot be masked by pump capacity, so it is reportable even when
        // per-part attribution is impossible.
        let sw = switch();
        let verifying = PickPhase::Verifying { vacuum_on_at: TimePoint::from_nanos(0) };
        assert_eq!(
            sw.evaluate(verifying, PickBreadth::MultiHead { heads: 8 }, &sw_reading(false, 500)),
            SwitchVerdict::GrossVacuumFault { heads: 8 }
        );
    }

    #[test]
    fn manifold_vacuum_is_reported_without_a_per_part_claim() {
        let sw = switch();
        let settling = PickPhase::Settling {
            vacuum_on_at: TimePoint::from_nanos(0),
            settle: DurationNs::from_millis(10),
        };
        // Inside the settle window: nothing concluded yet.
        assert_eq!(
            sw.evaluate(settling, PickBreadth::MultiHead { heads: 4 }, &sw_reading(false, 5)),
            SwitchVerdict::Nominal
        );
        // Past it, with vacuum: only "present on the manifold".
        assert_eq!(
            sw.evaluate(settling, PickBreadth::MultiHead { heads: 4 }, &sw_reading(true, 20)),
            SwitchVerdict::ManifoldVacuumPresent { heads: 4 }
        );
    }

    #[test]
    fn losing_vacuum_while_carrying_trips_and_holding_it_through_release_trips() {
        let sw = switch();
        let one = PickBreadth::SingleHead(HeadId(0));

        let dropped = sw.evaluate(PickPhase::Carrying, one, &sw_reading(false, 100));
        assert!(matches!(dropped, SwitchVerdict::Trip { code: FaultCode::VacuumDrop, .. }));
        assert_eq!(
            sw.evaluate(PickPhase::Carrying, one, &sw_reading(true, 100)),
            SwitchVerdict::Nominal
        );

        let releasing = PickPhase::Releasing { purge_on_at: TimePoint::from_nanos(0) };
        // Still holding vacuum after the purge: the part did not let go.
        assert!(matches!(
            sw.evaluate(releasing, one, &sw_reading(true, 100)),
            SwitchVerdict::Trip { .. }
        ));
        assert_eq!(sw.evaluate(releasing, one, &sw_reading(false, 100)), SwitchVerdict::Nominal);
    }

    // --- Per-head pneumatics (PneumaticBank) ---

    #[test]
    fn per_head_mutual_exclusion_is_enforced_but_heads_are_independent() {
        let bank = PneumaticBank::<8>::all_closed();
        // Head 0 takes vacuum.
        let bank = bank
            .command(HeadId(0), ValveId::VacuumPick, ValveCommand::Energise)
            .expect("vacuum on head 0");
        // The SAME head may not also blow — the per-head interlock refuses it.
        let refused = bank.command(HeadId(0), ValveId::PurgeBlow, ValveCommand::Energise);
        assert!(matches!(refused, Err(PneumaticError::Refused(_))), "same head: refused");

        // A DIFFERENT head may blow at the same instant. This is the whole point: mutual
        // exclusion is per head, not machine-wide.
        let bank = bank
            .command(HeadId(3), ValveId::PurgeBlow, ValveCommand::Energise)
            .expect("head 3 blows while head 0 holds vacuum");
        assert_eq!(
            bank.head(HeadId(0)).unwrap().commanded(ValveId::VacuumPick),
            ValveCommand::Energise
        );
        assert_eq!(
            bank.head(HeadId(3)).unwrap().commanded(ValveId::PurgeBlow),
            ValveCommand::Energise
        );
    }

    #[test]
    fn commanding_one_head_leaves_the_others_alone() {
        let bank = PneumaticBank::<8>::all_closed()
            .command(HeadId(5), ValveId::VacuumPick, ValveCommand::Energise)
            .expect("head 5");
        for h in 0..8u8 {
            let expected = if h == 5 { ValveCommand::Energise } else { ValveCommand::DeEnergise };
            assert_eq!(
                bank.head(HeadId(h)).unwrap().commanded(ValveId::VacuumPick),
                expected,
                "head {h}"
            );
        }
    }

    #[test]
    fn an_unknown_head_is_refused_not_wrapped_around() {
        let bank = PneumaticBank::<8>::all_closed();
        let e = bank.command(HeadId(8), ValveId::VacuumPick, ValveCommand::Energise);
        assert_eq!(e, Err(PneumaticError::UnknownHead { head: HeadId(8), heads: 8 }));
        assert!(bank.head(HeadId(99)).is_err());
    }

    #[test]
    fn heads_holding_vacuum_lists_exactly_those_energised() {
        let bank = PneumaticBank::<8>::all_closed()
            .command(HeadId(1), ValveId::VacuumPick, ValveCommand::Energise)
            .unwrap()
            .command(HeadId(6), ValveId::VacuumPick, ValveCommand::Energise)
            .unwrap();
        let holding: Vec<HeadId> = bank.heads_holding_vacuum().collect();
        assert_eq!(holding, vec![HeadId(1), HeadId(6)]);
    }

    #[test]
    fn close_all_drops_every_valve_on_every_head() {
        let bank = PneumaticBank::<8>::all_closed()
            .command(HeadId(0), ValveId::VacuumPick, ValveCommand::Energise)
            .unwrap()
            .command(HeadId(2), ValveId::PurgeBlow, ValveCommand::Energise)
            .unwrap();
        let stopped = bank.close_all();
        assert_eq!(stopped.heads_holding_vacuum().count(), 0);
        for h in 0..8u8 {
            let b = stopped.head(HeadId(h)).unwrap();
            assert_eq!(b.commanded(ValveId::VacuumPick), ValveCommand::DeEnergise);
            assert_eq!(b.commanded(ValveId::PurgeBlow), ValveCommand::DeEnergise);
        }
    }

    use super::*;

    fn interlock() -> VacuumInterlock {
        VacuumInterlock {
            thresholds: VacuumThresholds::from_legacy().expect("legacy thresholds are valid"),
            acquisition_grace: DurationNs::from_millis(300),
        }
    }

    fn reading(adc: i64, at_ms: u64) -> VacuumReading {
        VacuumReading {
            adc,
            received_at: TimePoint::from_nanos(at_ms * 1_000_000),
            cycle: CycleStamp(1),
        }
    }

    #[test]
    fn valves_cannot_both_be_energised() {
        let bank = ValveBank::all_closed();
        let with_vac = bank
            .command(ValveId::VacuumPick, ValveCommand::Energise)
            .expect("vacuum alone is fine");
        assert_eq!(
            with_vac.command(ValveId::PurgeBlow, ValveCommand::Energise),
            Err(ValveRefusal::WouldViolateMutualExclusion)
        );
        // Releasing vacuum first makes purge legal.
        let released = with_vac
            .command(ValveId::VacuumPick, ValveCommand::DeEnergise)
            .expect("de-energise always allowed");
        assert!(released.command(ValveId::PurgeBlow, ValveCommand::Energise).is_ok());
    }

    #[test]
    fn de_energise_is_always_permitted_so_a_stop_can_always_close_valves() {
        let bank = ValveBank::all_closed();
        for valve in [ValveId::VacuumPick, ValveId::PurgeBlow] {
            assert!(bank.command(valve, ValveCommand::DeEnergise).is_ok());
        }
    }

    #[test]
    fn purge_window_is_enforced() {
        assert!(ValveBank::validate_purge(DurationNs::from_millis(80)).is_ok());
        assert!(ValveBank::validate_purge(DurationNs::from_millis(200)).is_ok());
        assert_eq!(
            ValveBank::validate_purge(DurationNs::from_millis(79)),
            Err(ValveRefusal::PurgeDurationOutOfRange { requested_ms: 79 })
        );
        assert_eq!(
            ValveBank::validate_purge(DurationNs::from_millis(201)),
            Err(ValveRefusal::PurgeDurationOutOfRange { requested_ms: 201 })
        );
    }

    #[test]
    fn hysteresis_band_does_not_chatter_between_150_and_156() {
        let t = VacuumThresholds::from_legacy().expect("valid");
        let mid = reading(153, 0);
        // 153 is neither "newly seated" nor "lost" — that is the whole point of the band.
        assert!(!t.indicates_seated(&mid));
        assert!(!t.indicates_loss(&mid));
        assert!(t.indicates_seated(&reading(156, 0)));
        assert!(t.indicates_loss(&reading(149, 0)));
    }

    #[test]
    fn out_of_range_adc_is_a_sensor_fault_not_extreme_vacuum() {
        let v = interlock().evaluate(PickPhase::Carrying, &reading(9999, 0));
        assert!(matches!(
            v,
            InterlockVerdict::Trip { code: FaultCode::VacuumSensorImplausible, .. }
        ));
    }

    #[test]
    fn settling_does_not_trip_before_the_package_delay_elapses() {
        let phase = PickPhase::Settling {
            vacuum_on_at: TimePoint::from_nanos(0),
            settle: DurationNs::from_millis(1500),
        };
        // IC package, 100 ms in, no vacuum yet: entirely normal.
        assert_eq!(interlock().evaluate(phase, &reading(10, 100)), InterlockVerdict::Nominal);
    }

    #[test]
    fn verifying_trips_only_after_the_grace_period() {
        let phase = PickPhase::Verifying { vacuum_on_at: TimePoint::from_nanos(0) };
        let il = interlock();
        assert_eq!(il.evaluate(phase, &reading(10, 100)), InterlockVerdict::Nominal);
        assert!(matches!(
            il.evaluate(phase, &reading(10, 400)),
            InterlockVerdict::Trip { code: FaultCode::VacuumNeverAchieved, .. }
        ));
        assert_eq!(il.evaluate(phase, &reading(160, 400)), InterlockVerdict::Seated);
    }

    #[test]
    fn losing_vacuum_while_carrying_is_a_dropped_component() {
        assert!(matches!(
            interlock().evaluate(PickPhase::Carrying, &reading(149, 0)),
            InterlockVerdict::Trip { code: FaultCode::VacuumDrop, .. }
        ));
        assert_eq!(
            interlock().evaluate(PickPhase::Carrying, &reading(151, 0)),
            InterlockVerdict::Nominal
        );
    }

    #[test]
    fn a_part_still_stuck_after_a_full_purge_is_a_fault() {
        let phase = PickPhase::Releasing { purge_on_at: TimePoint::from_nanos(0) };
        let il = interlock();
        // Mid-purge, still reading seated: not yet a fault.
        assert_eq!(il.evaluate(phase, &reading(160, 100)), InterlockVerdict::Nominal);
        assert!(matches!(
            il.evaluate(phase, &reading(160, 250)),
            InterlockVerdict::Trip { code: FaultCode::ComponentNotReleased, .. }
        ));
        assert_eq!(il.evaluate(phase, &reading(10, 250)), InterlockVerdict::Nominal);
    }

    #[test]
    fn legacy_thresholds_are_migrated_and_not_yet_validated() {
        let t = VacuumThresholds::from_legacy().expect("valid");
        assert!(!t.seated.is_production_grade());
        assert!(matches!(
            t.seated.source(),
            ParameterSource::MigratedLegacyCalibration { legacy_field } if legacy_field.starts_with("gdsj.txt")
        ));
        // Uncertainty is the quantisation of the reading, not an invented zero.
        assert_eq!(t.seated.uncertainty(), 1);
    }
}
