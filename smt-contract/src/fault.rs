//! Fault engine (ARCH-SMT-3.1 §4).
//!
//! Three axioms are load-bearing here and each is enforced by a type, not a comment:
//!
//! - **A2 — the fault code is authoritative.** [`FaultEvent`] carries a
//!   [`FaultCode`] and a cycle, and nothing else. There is no severity field for a
//!   caller to populate, so a subsystem *cannot* declare its own fault "minor".
//!   [`FaultPolicy`] is the only place severity, response, latch, isolation and reset
//!   authority are decided.
//! - **A5 — the response is a function of the active fault SET.** [`arbitrate`] is
//!   not `max(severity)`. Combinations change the answer, and the combination rules
//!   are an explicit table in this file so that changing one is a reviewable diff.
//! - **A3 — reset is not fault-clear.** A sensor going healthy does not clear a
//!   latch, and clearing a latch does not return the machine to production.
//!   [`ResetRequest`] demands operator identity, authorisation level, wall-clock
//!   time, machine state and safety state, and [`FaultEngine::apply_reset`] refuses
//!   requests that do not satisfy every one.
//!
//! # ⚠ Safety-relevant module
//!
//! Every response this engine produces is *advisory to software*. No fault this engine
//! raises reaches the machine's E-stop, which software can neither trigger nor read
//! (see [`crate::safety_state`]), so [`FaultResponse::ImmediateStop`] means "the host
//! will ask the MCU to stop", not "power has been removed". If the host has crashed, the link is cut, or the
//! firmware has hung, no response in this file happens at all. The MCU's own
//! watchdog is the last line of defence and it is software too.
//!
//! Fault codes here are drawn from what this machine can actually detect given its
//! real sensors: the vacuum ADC (`gdsj.txt` thresholds), limit switches, serial link
//! health, and vision alignment confidence. [`FaultCode::AxisFollowingError`] exists
//! but is *conditional*: it can only ever be raised for an axis whose drive reports
//! encoder position back to the host. See [`FaultCode::requires_position_feedback`].

use crate::machine_state::MachineState;
use crate::physical_parameter::AxisId;
use crate::safety_state::SafetyState;
use crate::time::{CycleStamp, WallClock};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// A detectable fault condition.
///
/// The numeric codes are stable wire identifiers: they appear in evidence records and
/// operator logs and must never be renumbered. Ranges are grouped by subsystem —
/// 1xx link, 2xx motion, 3xx pneumatic, 4xx vision, 5xx configuration/evidence,
/// 9xx safety.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[repr(u16)]
pub enum FaultCode {
    // --- 1xx: serial link -------------------------------------------------
    /// Serial frame checksum mismatch. A single corrupt frame is a warning; a rate of
    /// them is what [`crate::runtime_contract::LinkProof`] degrades on.
    FrameCorrupt = 101,
    /// No valid frame received from the MCU within the configured timeout.
    LinkTimeout = 102,
    /// Frame sequence number went backwards or skipped more than the allowed gap.
    FrameSequenceFault = 103,
    /// The firmware reported a protocol or build version the host does not recognise.
    /// Continuing would mean interpreting payload bytes by guesswork.
    FirmwareProtocolMismatch = 104,
    /// The host's supervisory loop overran its declared budget (Axiom A4). A missed
    /// deadline is a fault, not a performance statistic.
    HostCycleOverrun = 105,

    // --- 2xx: motion ------------------------------------------------------
    /// A limit switch was hit outside of an expected homing/jog operation.
    ///
    /// # Confirmed against the machine's own software (2026-09-13)
    ///
    /// This machine's boards **report** limit hits: `x+`, `x-`, `y+`, `y-` name which end of
    /// which axis (`docs/udp-protocol.md` §10.31). The vendor's host answers by latching a
    /// flag — `Piq8VH7uXG`, the most-read guard in its whole program, 54 read sites across
    /// 50 methods — and refusing everything afterwards with
    /// `限位报警，请先复位解除报警`: "limit alarm, reset the machine first to clear it".
    ///
    /// So the policy chosen here before any of that was known turns out to match the
    /// machine on three of four counts: it latches, it needs a manual reset, and it isolates
    /// the whole machine.
    ///
    /// ⚠ **The fourth diverges deliberately.** The vendor lets any operator clear this by
    /// pressing `复位`; this table requires [`ResetAuthority::Maintenance`]. Ours is
    /// stricter, and it stays stricter: an axis that reached a hardware limit did so because
    /// something was wrong with a number, a fixture or a mechanism, and a button that makes
    /// the message go away is not a diagnosis. The divergence is recorded rather than
    /// reconciled.
    ///
    /// ⚠ **And this fault does not stand in for a hardware safety function.** The board
    /// reports; the *host* stops, by sending `106r` over the same network that may be the
    /// reason it is not listening. `SafetyResidual::NoControllerSideTravelLimit` is
    /// unchanged — see `docs/SAFETY-RESIDUALS.md`, 2026-09-13.
    UnexpectedLimitSwitch = 201,
    /// A commanded setpoint would leave the axis's soft workspace. Refused before
    /// transmission, so this is a rejected command, not a crash that happened.
    AxisSoftLimitViolation = 202,
    /// Measured position deviated from commanded by more than the allowed error.
    ///
    /// **Only raisable for axes with position feedback.** If the R axis turns out to
    /// be an open-loop stepper, this fault is not merely unimplemented for R, it is
    /// undetectable, and a lost step will silently corrupt the placement angle. See
    /// [`crate::safety_state::SafetyResidual::UnverifiedRotationFeedback`].
    AxisFollowingError = 203,
    /// The MCU rejected a commanded move (its own limit check, or a busy axis).
    AxisCommandRejected = 204,

    // --- 3xx: pneumatic ---------------------------------------------------
    /// Vacuum lost while carrying a component: a part has been dropped.
    VacuumDrop = 301,
    /// Vacuum never reached the seating threshold within the acquisition grace period.
    VacuumNeverAchieved = 302,
    /// Vacuum ADC reading outside the sensor's physical range.
    VacuumSensorImplausible = 303,
    /// The component did not release after a full purge pulse.
    ComponentNotReleased = 304,
    /// A valve command that would open vacuum and purge simultaneously was attempted.
    /// The command was refused; this fault records that something tried.
    ValveInterlockViolation = 305,
    /// A feeder failed to advance its tape after `CMD_FEEDER_TRIGGER`.
    FeederJam = 306,

    // --- 4xx: vision ------------------------------------------------------
    /// Vision alignment confidence below the configured acceptance threshold.
    VisionAlignmentLowConfidence = 401,
    /// No image frame arrived within the trigger-to-result deadline.
    VisionFrameTimeout = 402,
    /// The computed correction exceeded the maximum the constraint engine will apply.
    /// Applying it anyway is how a mis-registration becomes a crash.
    VisionCorrectionOutOfBounds = 403,

    // --- 5xx: configuration and evidence ---------------------------------
    /// Machine profile hash at arm time does not match the frozen profile on record.
    ProfileHashMismatch = 501,
    /// A calibration artefact is outside its declared validity window.
    CalibrationExpired = 502,
    /// A placement provenance record could not be persisted. Axiom A7 makes evidence
    /// a product feature, so losing it is a fault, not a logging inconvenience.
    EvidenceWriteFailure = 503,

    // --- 6xx: board transport ---------------------------------------------
    /// A board-transport command was issued that [`crate::conveyor::Conveyor`] refused:
    /// a rail commanded to run with a nozzle down, a second board loaded onto the first,
    /// a hand-off to a machine that has not said it is ready.
    ///
    /// Filed as a fault rather than swallowed as a return value because a supervisor that
    /// keeps issuing refused transport commands is a supervisor that has lost track of
    /// where the board is, and the next command it gets right is the dangerous one.
    BoardTransportRefused = 601,
    /// Placement was commanded with no board declared in place.
    ///
    /// ⚠ On this machine the clamp output is not mapped
    /// ([`crate::conveyor::TransportGap::ClampNotMapped`]), so "in place" is the host's
    /// assertion. This code catches the case where even that assertion was never made.
    BoardNotInPlace = 602,

    // --- 9xx: safety ------------------------------------------------------
    /// Hardware E-stop asserted.
    ///
    /// Reachable on this machine: the button cuts motor power *and* the controller stays
    /// locked out until it is released, so its state reaches the controller
    /// (owner-confirmed 2026-09-07, `docs/SAFETY-RESIDUALS.md`).
    ///
    /// ⚠ Which controller input carries it is not yet mapped in our own firmware, so
    /// nothing in this workspace raises this code from a real input yet. The stop itself
    /// does not depend on that mapping — it is a power path — but the *record* of it does.
    HardwareEstop = 901,
    /// The operator pressed the software stop in the UI. This is a *request* travelling
    /// through the same fallible software path as everything else: the host, the link,
    /// the firmware and the drive all have to be alive for it to arrive. The E-stop
    /// button is the one that does not need any of them, which is why this is not a
    /// substitute for it.
    OperatorStopRequest = 902,
}

impl FaultCode {
    /// Every fault code, for exhaustive policy-table checks.
    pub const ALL: [FaultCode; 25] = [
        FaultCode::FrameCorrupt,
        FaultCode::LinkTimeout,
        FaultCode::FrameSequenceFault,
        FaultCode::FirmwareProtocolMismatch,
        FaultCode::HostCycleOverrun,
        FaultCode::UnexpectedLimitSwitch,
        FaultCode::AxisSoftLimitViolation,
        FaultCode::AxisFollowingError,
        FaultCode::AxisCommandRejected,
        FaultCode::VacuumDrop,
        FaultCode::VacuumNeverAchieved,
        FaultCode::VacuumSensorImplausible,
        FaultCode::ComponentNotReleased,
        FaultCode::ValveInterlockViolation,
        FaultCode::FeederJam,
        FaultCode::VisionAlignmentLowConfidence,
        FaultCode::VisionFrameTimeout,
        FaultCode::VisionCorrectionOutOfBounds,
        FaultCode::ProfileHashMismatch,
        FaultCode::CalibrationExpired,
        FaultCode::EvidenceWriteFailure,
        FaultCode::BoardTransportRefused,
        FaultCode::BoardNotInPlace,
        FaultCode::HardwareEstop,
        FaultCode::OperatorStopRequest,
    ];

    /// The stable numeric identifier used in evidence records and operator logs.
    #[must_use]
    pub const fn number(self) -> u16 {
        self as u16
    }

    /// Whether raising this fault for an axis presupposes that the axis reports
    /// measured position.
    ///
    /// Used to prevent the fault engine from claiming a detection capability the
    /// hardware does not have: absence of this fault on a feedback-less axis means
    /// "cannot tell", never "all good".
    #[must_use]
    pub const fn requires_position_feedback(self) -> bool {
        matches!(self, FaultCode::AxisFollowingError)
    }
}

/// Policy-assigned severity. Never supplied by the caller (Axiom A2).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum Severity {
    /// Recorded, production continues.
    Warning,
    /// Production continues under a degraded-mode contract.
    Degraded,
    /// Motion is brought to a controlled halt.
    Stop,
    /// Motion is halted as fast as the drives allow, accepting position loss.
    EmergencyStop,
}

/// What the machine does in response.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum FaultResponse {
    /// Record it and continue.
    LogOnly,
    /// Continue under [`crate::degraded`]'s reduced-envelope contract.
    RestrictToDegradedMode,
    /// Decelerate on the programmed ramp, then hold position.
    ControlledStop,
    /// Stop as fast as the drives allow. Position may be lost, so re-homing is
    /// required before the machine can be armed again.
    ImmediateStop,
}

impl FaultResponse {
    /// Ordering for "which response wins". Explicit rather than derived from the
    /// enum's declaration order, because a future insertion must not silently
    /// reorder severity.
    #[must_use]
    pub const fn rank(self) -> u8 {
        match self {
            FaultResponse::LogOnly => 0,
            FaultResponse::RestrictToDegradedMode => 1,
            FaultResponse::ControlledStop => 2,
            FaultResponse::ImmediateStop => 3,
        }
    }
}

/// How long a fault holds once raised. Axiom A2: this is a state machine
/// ([`LatchState`]), not an enum comment.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum LatchMode {
    /// Clears automatically as soon as the underlying condition clears.
    Transient,
    /// Holds until the end of the cycle in which the condition cleared, then clears.
    /// Prevents a marginal condition from flickering the response on and off within
    /// a single placement.
    CycleLatched,
    /// Holds until an authorised [`ResetRequest`] is presented AND accepted, and only
    /// once the underlying condition has itself cleared.
    ManualReset,
    /// Holds until a full power cycle plus self-test, regardless of any reset request.
    PowerCycle,
}

/// What must be taken out of service while a fault is latched (Axiom A9).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum Isolation {
    /// Nothing is quarantined; the fault is informational.
    None,
    /// One motion axis is quarantined. No command may depend on it.
    Axis(AxisId),
    /// The pneumatic pick path is quarantined: no picks may be attempted.
    PickPath,
    /// The vision-guided correction path is quarantined; placement may continue only
    /// under a policy that permits uncorrected placement, if one exists.
    VisionCorrection,
    /// The whole machine is quarantined. Nothing may be commanded.
    WholeMachine,
}

/// The thing a fault is about.
///
/// Faults are keyed by `(code, subject)`, not by code alone: the X axis and the Y
/// axis can each have a following error at the same time, and clearing one must not
/// clear the other. It also lets [`IsolationRule::SubjectAxis`] quarantine the axis
/// that actually faulted rather than a hard-coded one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum FaultSubject {
    /// The machine as a whole. The right subject for link, profile and evidence faults.
    Machine,
    /// One motion axis.
    Axis(AxisId),
    /// One feeder slot, 1-based, matching the legacy `fdsj.txt` slot numbering.
    FeederSlot(u8),
    /// One nozzle, by its legacy number (501 / 503 / 505).
    Nozzle(u16),
    /// The vision subsystem.
    Vision,
}

/// What a policy row says to quarantine. Resolved against the faulting subject to
/// produce an [`Isolation`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum IsolationRule {
    /// Quarantine nothing.
    None,
    /// Quarantine the axis the fault was raised against.
    SubjectAxis,
    /// Quarantine the pneumatic pick path.
    PickPath,
    /// Quarantine the vision-guided correction path.
    VisionCorrection,
    /// Quarantine the whole machine.
    WholeMachine,
}

impl IsolationRule {
    /// Resolve this rule against the subject the fault was raised for.
    ///
    /// A [`IsolationRule::SubjectAxis`] rule given a non-axis subject resolves to
    /// [`Isolation::WholeMachine`], not to [`Isolation::None`]. A rule that meant to
    /// quarantine *something* must never end up quarantining nothing because the
    /// caller passed an unexpected subject.
    #[must_use]
    pub const fn resolve(self, subject: FaultSubject) -> Isolation {
        match self {
            IsolationRule::None => Isolation::None,
            IsolationRule::SubjectAxis => match subject {
                FaultSubject::Axis(axis) => Isolation::Axis(axis),
                _ => Isolation::WholeMachine,
            },
            IsolationRule::PickPath => Isolation::PickPath,
            IsolationRule::VisionCorrection => Isolation::VisionCorrection,
            IsolationRule::WholeMachine => Isolation::WholeMachine,
        }
    }

    /// Stable ordinal for the policy fingerprint.
    #[must_use]
    pub const fn ordinal(self) -> u8 {
        match self {
            IsolationRule::None => 0,
            IsolationRule::SubjectAxis => 1,
            IsolationRule::PickPath => 2,
            IsolationRule::VisionCorrection => 3,
            IsolationRule::WholeMachine => 4,
        }
    }
}

/// Who is permitted to clear a latch, and how.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum ResetAuthority {
    /// A logged-in operator may reset.
    Operator,
    /// Only maintenance-level authorisation may reset. Used where clearing the fault
    /// implies someone physically inspected the machine.
    Maintenance,
    /// No software reset exists; the machine must be power-cycled.
    PowerCycleOnly,
}

/// Authorisation level held by whoever is asking.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum AuthorizationLevel {
    /// Can run production and clear operator-resettable faults.
    Operator,
    /// Everything an operator can do, plus maintenance-resettable faults.
    Maintenance,
}

impl AuthorizationLevel {
    /// Whether this level satisfies `required`.
    #[must_use]
    pub const fn satisfies(self, required: ResetAuthority) -> bool {
        match required {
            ResetAuthority::Operator => true,
            ResetAuthority::Maintenance => matches!(self, AuthorizationLevel::Maintenance),
            ResetAuthority::PowerCycleOnly => false,
        }
    }
}

/// The complete policy for one fault code. Policy is the only severity authority.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct FaultPolicy {
    /// The code this policy governs.
    pub code: FaultCode,
    /// Policy-assigned severity.
    pub severity: Severity,
    /// Policy-assigned response.
    pub response: FaultResponse,
    /// Policy-assigned latch behaviour.
    pub latch: LatchMode,
    /// What is taken out of service while latched, resolved against the faulting
    /// subject at decision time.
    pub isolation: IsolationRule,
    /// Who may clear the latch.
    pub reset: ResetAuthority,
}

/// The default policy table.
///
/// This table is hashed into the frozen machine profile (see
/// [`policy_table_fingerprint`]). Changing a row changes the fingerprint, which
/// invalidates the profile and forces a re-qualification — that is deliberate. A
/// severity change must be a change-request event, not a quiet code edit.
#[must_use]
pub fn default_policy_table() -> Vec<FaultPolicy> {
    use FaultCode as C;
    use FaultResponse::*;
    use IsolationRule as I;
    use LatchMode::*;
    use ResetAuthority as R;
    use Severity::*;

    let p = |code, severity, response, latch, isolation, reset| FaultPolicy {
        code,
        severity,
        response,
        latch,
        isolation,
        reset,
    };

    vec![
        // --- link ---------------------------------------------------------
        // A single corrupt frame is expected on any real UART; the *rate* is what
        // matters and that is the RuntimeContract's job, not a per-frame fault.
        p(C::FrameCorrupt, Warning, LogOnly, Transient, I::None, R::Operator),
        // No frames at all means we have lost the ability to command a stop. The MCU
        // watchdog should already be stopping locally; we cannot verify that it did.
        p(C::LinkTimeout, EmergencyStop, ImmediateStop, ManualReset, I::WholeMachine, R::Operator),
        p(
            C::FrameSequenceFault,
            Degraded,
            RestrictToDegradedMode,
            CycleLatched,
            I::None,
            R::Operator,
        ),
        // Misreading payload bytes is unbounded-consequence: a position field parsed
        // with the wrong layout can command a full-travel move.
        p(
            C::FirmwareProtocolMismatch,
            EmergencyStop,
            ImmediateStop,
            PowerCycle,
            I::WholeMachine,
            R::PowerCycleOnly,
        ),
        p(
            C::HostCycleOverrun,
            Degraded,
            RestrictToDegradedMode,
            CycleLatched,
            I::None,
            R::Operator,
        ),
        // --- motion -------------------------------------------------------
        p(
            C::UnexpectedLimitSwitch,
            EmergencyStop,
            ImmediateStop,
            ManualReset,
            I::WholeMachine,
            R::Maintenance,
        ),
        p(
            C::AxisSoftLimitViolation,
            Stop,
            ControlledStop,
            ManualReset,
            I::WholeMachine,
            R::Operator,
        ),
        // Requires someone to look at the axis; a following error that clears itself
        // is exactly the kind of thing that recurs at the worst moment.
        p(C::AxisFollowingError, Stop, ControlledStop, ManualReset, I::SubjectAxis, R::Maintenance),
        p(C::AxisCommandRejected, Stop, ControlledStop, ManualReset, I::WholeMachine, R::Operator),
        // --- pneumatic ----------------------------------------------------
        // A dropped part is loose on the board. Continuing would place further parts
        // on top of it.
        p(C::VacuumDrop, Stop, ControlledStop, ManualReset, I::PickPath, R::Operator),
        p(C::VacuumNeverAchieved, Stop, ControlledStop, ManualReset, I::PickPath, R::Operator),
        p(
            C::VacuumSensorImplausible,
            EmergencyStop,
            ImmediateStop,
            ManualReset,
            I::PickPath,
            R::Maintenance,
        ),
        p(C::ComponentNotReleased, Stop, ControlledStop, ManualReset, I::PickPath, R::Operator),
        // Something in software tried to open both valves. That is a logic defect, and
        // it must be looked at by maintenance rather than clicked away.
        p(
            C::ValveInterlockViolation,
            EmergencyStop,
            ImmediateStop,
            ManualReset,
            I::PickPath,
            R::Maintenance,
        ),
        p(C::FeederJam, Stop, ControlledStop, ManualReset, I::PickPath, R::Operator),
        // --- vision -------------------------------------------------------
        p(
            C::VisionAlignmentLowConfidence,
            Degraded,
            RestrictToDegradedMode,
            CycleLatched,
            I::VisionCorrection,
            R::Operator,
        ),
        p(
            C::VisionFrameTimeout,
            Degraded,
            RestrictToDegradedMode,
            CycleLatched,
            I::VisionCorrection,
            R::Operator,
        ),
        p(
            C::VisionCorrectionOutOfBounds,
            Stop,
            ControlledStop,
            ManualReset,
            I::VisionCorrection,
            R::Maintenance,
        ),
        // --- configuration and evidence ------------------------------------
        p(
            C::ProfileHashMismatch,
            EmergencyStop,
            ImmediateStop,
            ManualReset,
            I::WholeMachine,
            R::Maintenance,
        ),
        p(
            C::CalibrationExpired,
            Stop,
            ControlledStop,
            ManualReset,
            I::WholeMachine,
            R::Maintenance,
        ),
        // Axiom A7: a placement whose provenance was not recorded did not happen in a
        // qualifiable sense. Stopping is cheaper than an unqualifiable board.
        p(C::EvidenceWriteFailure, Stop, ControlledStop, ManualReset, I::WholeMachine, R::Operator),
        // --- board transport -------------------------------------------------
        // A refused transport command latches for the cycle rather than needing a person:
        // the refusal already prevented the move, and the supervisor is expected to
        // re-plan. Repeating it every cycle is what the latch makes visible.
        p(
            C::BoardTransportRefused,
            Stop,
            ControlledStop,
            CycleLatched,
            I::WholeMachine,
            R::Operator,
        ),
        // Manual reset: placing onto a board nobody clamped puts every part on it out by
        // however far the board slipped, so clearing this means a person looked at it.
        p(C::BoardNotInPlace, Stop, ControlledStop, ManualReset, I::WholeMachine, R::Operator),
        // --- safety --------------------------------------------------------
        p(
            C::HardwareEstop,
            EmergencyStop,
            ImmediateStop,
            PowerCycle,
            I::WholeMachine,
            R::PowerCycleOnly,
        ),
        p(C::OperatorStopRequest, Stop, ControlledStop, ManualReset, I::WholeMachine, R::Operator),
    ]
}

/// A stable fingerprint of a policy table, for freezing into the machine profile.
///
/// FNV-1a over a canonical encoding of every row, in code order. Implemented here
/// rather than pulled from a crypto crate because this crate takes no I/O or
/// heavyweight dependencies; the fingerprint's job is change detection, not
/// tamper resistance. The profile compiler layers a real content hash on top.
#[must_use]
pub fn policy_table_fingerprint(policies: &[FaultPolicy]) -> u64 {
    const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;

    let mut rows: Vec<&FaultPolicy> = policies.iter().collect();
    rows.sort_by_key(|p| p.code.number());

    let mut hash = FNV_OFFSET;
    let mut eat = |byte: u8| {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(FNV_PRIME);
    };
    for row in rows {
        for b in row.code.number().to_be_bytes() {
            eat(b);
        }
        eat(row.severity as u8);
        eat(row.response.rank());
        eat(row.latch as u8);
        eat(row.isolation.ordinal());
        eat(row.reset as u8);
    }
    hash
}

/// A caller reports a code, the subject it concerns, and a cycle. Nothing else.
///
/// No severity field exists here on purpose (Axiom A2). If you find yourself wanting
/// to add one, what you actually want is a new [`FaultCode`] with its own policy row.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct FaultEvent {
    /// What was detected.
    pub code: FaultCode,
    /// What it was detected on.
    pub subject: FaultSubject,
    /// When, in supervisory cycles.
    pub cycle: CycleStamp,
}

impl FaultEvent {
    /// A fault concerning the machine as a whole.
    #[must_use]
    pub const fn machine(code: FaultCode, cycle: CycleStamp) -> Self {
        FaultEvent { code, subject: FaultSubject::Machine, cycle }
    }

    /// A fault concerning one axis.
    #[must_use]
    pub const fn axis(code: FaultCode, axis: AxisId, cycle: CycleStamp) -> Self {
        FaultEvent { code, subject: FaultSubject::Axis(axis), cycle }
    }
}

/// The live state of one fault's latch. Axiom A2: the latch is a state machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LatchState {
    /// Never raised, or fully cleared.
    Inactive,
    /// The underlying condition is present right now.
    Active {
        /// Cycle at which the condition was first observed.
        since: CycleStamp,
    },
    /// The condition has gone away but the latch still holds. This is the state Axiom
    /// A3 exists to name: healthy sensor, machine still has no right to run.
    HeldConditionCleared {
        /// Cycle at which the condition was first observed.
        since: CycleStamp,
        /// Cycle at which the condition went away.
        cleared_at: CycleStamp,
    },
    /// Latched until power cycle. No reset request can clear this.
    AwaitingPowerCycle {
        /// Cycle at which the condition was first observed.
        since: CycleStamp,
    },
}

impl LatchState {
    /// Whether this latch currently contributes to the active fault set.
    #[must_use]
    pub const fn is_holding(self) -> bool {
        !matches!(self, LatchState::Inactive)
    }
}

/// The decision produced by one arbitration pass.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FaultDecision {
    /// The arbitrated response for the whole active set.
    pub response: FaultResponse,
    /// The codes currently holding, whether or not their conditions are still present.
    /// This is the set Axiom A5 arbitrates over.
    pub active_set: BTreeSet<FaultCode>,
    /// The same faults with their subjects, for the operator display and the
    /// quarantine engine.
    pub active_faults: Vec<(FaultCode, FaultSubject)>,
    /// Everything that must be treated as quarantined while these faults hold.
    pub isolation: BTreeSet<Isolation>,
    /// Whether any holding fault requires a power cycle. If so, no reset request will
    /// return the machine to service.
    pub requires_power_cycle: bool,
}

/// Axiom A5: arbitration over the fault SET, not `max(severity)` of one event.
///
/// The explicit combination rules come first and are the whole reason this function
/// is not a one-liner. Each is a case where the combination is worse than either
/// fault alone, and where taking the maximum of the individual responses would
/// under-react.
///
/// Arbitration is over codes, not subjects: two axes with following errors are not
/// worse than one for the purpose of *choosing a response* — both give a controlled
/// stop — though they do quarantine two different axes. Subject-level consequences
/// belong to [`Isolation`], not here.
#[must_use]
pub fn arbitrate(active_set: &BTreeSet<FaultCode>, policies: &[FaultPolicy]) -> FaultResponse {
    use FaultCode::*;
    use FaultResponse::*;

    // Rule 1: a hardware E-stop is unconditional. ⚠ On this machine no input can raise
    // it yet — the fitted button has no readback contact (see `crate::safety_state`).
    if active_set.contains(&HardwareEstop) {
        return ImmediateStop;
    }

    // Rule 2: the link is gone AND we do not know whether a part is still on the
    // nozzle. Individually, VacuumDrop is a ControlledStop — a ramped deceleration
    // that keeps position. But a controlled stop is a *commanded* manoeuvre, and with
    // the link down we cannot command anything or verify that a ramp is happening.
    // Never assume "safe" by default.
    if active_set.contains(&LinkTimeout)
        && (active_set.contains(&VacuumDrop) || active_set.contains(&VacuumNeverAchieved))
    {
        return ImmediateStop;
    }

    // Rule 3: degraded vision plus a following error. Each alone is survivable; together
    // the machine is placing parts it cannot see accurately, using an axis that is not
    // going where it is told. That combination places parts wrong with confidence.
    if active_set.contains(&AxisFollowingError)
        && (active_set.contains(&VisionAlignmentLowConfidence)
            || active_set.contains(&VisionFrameTimeout))
    {
        return ImmediateStop;
    }

    // Rule 4: a stuck component plus a feeder jam means the pick path is in an unknown
    // mechanical state with a part possibly still attached. Escalate above the
    // ControlledStop each would give on its own.
    if active_set.contains(&ComponentNotReleased) && active_set.contains(&FeederJam) {
        return ImmediateStop;
    }

    // Otherwise: the worst single policy response present in the set.
    active_set
        .iter()
        .filter_map(|code| policies.iter().find(|p| p.code == *code))
        .map(|p| p.response)
        .max_by_key(|r| r.rank())
        .unwrap_or(LogOnly)
}

/// Axiom A3: reset != fault clear.
///
/// Every field here is a precondition, not decoration. A reset with no operator
/// identity is not auditable; a reset evaluated against a stale machine state can
/// re-arm a machine whose situation has changed since the operator pressed the button.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResetRequest {
    /// Who is asking. Recorded in the evidence archive.
    pub operator_id: String,
    /// What they are authorised to do.
    pub authorization: AuthorizationLevel,
    /// Supervisory cycle at which the request was made. Compared against the current
    /// cycle to reject stale requests.
    pub cycle: CycleStamp,
    /// Wall-clock time, for the human-readable record.
    pub at: WallClock,
    /// The machine state the operator believed the machine to be in.
    pub observed_machine_state: MachineState,
    /// The safety state the operator believed the machine to be in.
    pub observed_safety_state: SafetyState,
}

/// Why a reset was refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ResetRefusal {
    /// The request's cycle is older than [`RESET_MAX_AGE_CYCLES`].
    Stale {
        /// How many cycles old the request was.
        age_cycles: u64,
    },
    /// The operator's view of the machine no longer matches reality.
    ObservationMismatch {
        /// What the operator believed.
        observed: MachineState,
        /// What is actually the case.
        actual: MachineState,
    },
    /// Resets are only accepted from [`MachineState::Faulted`].
    MachineNotFaulted {
        /// The machine's actual state.
        actual: MachineState,
    },
    /// The E-stop is still asserted, or the link is still down.
    SafetyStateBlocks {
        /// The blocking safety state.
        actual: SafetyState,
    },
    /// Nothing is latched; there is nothing to reset.
    NothingLatched,
    /// Every latched fault either still has its condition present, needs a power
    /// cycle, or needs authorisation this operator does not hold.
    NothingClearable {
        /// Faults whose underlying condition has not yet cleared.
        condition_still_present: Vec<(FaultCode, FaultSubject)>,
        /// Faults that require a power cycle.
        require_power_cycle: Vec<(FaultCode, FaultSubject)>,
        /// Faults that require higher authorisation.
        require_higher_authorization: Vec<(FaultCode, FaultSubject)>,
    },
}

/// The outcome of a reset request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ResetOutcome {
    /// At least one latch was cleared.
    ///
    /// **This is not permission to run.** Returning to production is a separate
    /// [`crate::machine_state::transition`] that re-checks the RuntimeContract and the
    /// safety snapshot from scratch. Axiom A3 in one sentence.
    Accepted {
        /// Latches that were cleared.
        cleared: Vec<(FaultCode, FaultSubject)>,
        /// Latches that remain, with the reason each survived.
        still_latched: Vec<(FaultCode, FaultSubject, LatchSurvivalReason)>,
    },
    /// Nothing was cleared.
    Refused {
        /// Why.
        reason: ResetRefusal,
    },
}

/// Why a latch survived a reset attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LatchSurvivalReason {
    /// The underlying condition is still present. A sensor that is still unhealthy
    /// cannot be reset away.
    ConditionStillPresent,
    /// The policy demands a power cycle.
    RequiresPowerCycle,
    /// The operator's authorisation level is insufficient for this fault's policy.
    InsufficientAuthorization,
}

/// How many cycles a reset request may be old before it is refused as stale.
pub const RESET_MAX_AGE_CYCLES: u64 = 50;

/// The fault engine: latch states keyed by `(code, subject)`, plus the policy table.
///
/// Holds no I/O and no clock. Every state change is driven by an explicit call, which
/// is what makes the whole engine replayable from an evidence log.
#[derive(Debug, Clone, PartialEq)]
pub struct FaultEngine {
    policies: Vec<FaultPolicy>,
    latches: BTreeMap<(FaultCode, FaultSubject), LatchState>,
}

impl FaultEngine {
    /// Build an engine over a policy table.
    #[must_use]
    pub fn new(policies: Vec<FaultPolicy>) -> Self {
        FaultEngine { policies, latches: BTreeMap::new() }
    }

    /// Build an engine over [`default_policy_table`].
    #[must_use]
    pub fn with_default_policy() -> Self {
        FaultEngine::new(default_policy_table())
    }

    /// The policy for a code, if the table has one.
    #[must_use]
    pub fn policy(&self, code: FaultCode) -> Option<&FaultPolicy> {
        self.policies.iter().find(|p| p.code == code)
    }

    /// The current latch state of one `(code, subject)` pair.
    #[must_use]
    pub fn latch_state(&self, code: FaultCode, subject: FaultSubject) -> LatchState {
        self.latches.get(&(code, subject)).copied().unwrap_or(LatchState::Inactive)
    }

    /// Record that a fault condition is currently present.
    ///
    /// A code with no policy row is *not* ignored: it is latched as if it required a
    /// manual reset, because an unknown fault is the one you least want to swallow.
    pub fn observe_active(&mut self, event: FaultEvent) {
        let power_cycle =
            self.policy(event.code).is_some_and(|p| matches!(p.latch, LatchMode::PowerCycle));
        let key = (event.code, event.subject);
        let next = match self.latch_state(event.code, event.subject) {
            LatchState::Inactive => {
                if power_cycle {
                    LatchState::AwaitingPowerCycle { since: event.cycle }
                } else {
                    LatchState::Active { since: event.cycle }
                }
            }
            // Condition came back before the latch was cleared: it is Active again,
            // keeping the original onset cycle so the record shows the true duration.
            LatchState::HeldConditionCleared { since, .. } => LatchState::Active { since },
            other => other,
        };
        self.latches.insert(key, next);
    }

    /// Record that a fault condition is no longer present.
    ///
    /// This is where Axiom A3 lives: for a `ManualReset` or `PowerCycle` latch, the
    /// condition clearing moves the latch to a *held* state, not to `Inactive`.
    pub fn observe_cleared(&mut self, code: FaultCode, subject: FaultSubject, cycle: CycleStamp) {
        let key = (code, subject);
        let current = self.latch_state(code, subject);
        if current == LatchState::Inactive {
            return;
        }
        let Some(policy) = self.policy(code).copied() else {
            // Unknown code: treat as manual-reset, matching observe_active.
            if let LatchState::Active { since } = current {
                self.latches
                    .insert(key, LatchState::HeldConditionCleared { since, cleared_at: cycle });
            }
            return;
        };
        let next = match (policy.latch, current) {
            (LatchMode::PowerCycle, s) => s,
            (LatchMode::Transient, _) => LatchState::Inactive,
            (LatchMode::CycleLatched | LatchMode::ManualReset, LatchState::Active { since }) => {
                LatchState::HeldConditionCleared { since, cleared_at: cycle }
            }
            (_, other) => other,
        };
        self.latches.insert(key, next);
    }

    /// End-of-cycle housekeeping: clear `CycleLatched` faults whose condition cleared
    /// in an earlier cycle.
    ///
    /// Call once per supervisory cycle, after all observations for that cycle. A
    /// cycle-latched fault deliberately survives the cycle it cleared in, so that a
    /// marginal condition cannot flicker the response on and off inside one placement.
    pub fn end_of_cycle(&mut self, cycle: CycleStamp) {
        let to_clear: Vec<(FaultCode, FaultSubject)> = self
            .latches
            .iter()
            .filter(|((code, _), state)| {
                let cycle_latched =
                    self.policy(*code).is_some_and(|p| matches!(p.latch, LatchMode::CycleLatched));
                match state {
                    LatchState::HeldConditionCleared { cleared_at, .. } => {
                        cycle_latched && *cleared_at < cycle
                    }
                    _ => false,
                }
            })
            .map(|(key, _)| *key)
            .collect();
        for key in to_clear {
            self.latches.insert(key, LatchState::Inactive);
        }
    }

    /// Every `(code, subject)` currently holding a latch.
    #[must_use]
    pub fn active_faults(&self) -> Vec<(FaultCode, FaultSubject)> {
        self.latches.iter().filter(|(_, s)| s.is_holding()).map(|(key, _)| *key).collect()
    }

    /// Every code currently holding a latch, deduplicated across subjects. This is the
    /// set [`arbitrate`] consumes.
    #[must_use]
    pub fn active_set(&self) -> BTreeSet<FaultCode> {
        self.active_faults().into_iter().map(|(code, _)| code).collect()
    }

    /// Arbitrate the current active set into a decision.
    #[must_use]
    pub fn decide(&self) -> FaultDecision {
        let active_faults = self.active_faults();
        let active_set: BTreeSet<FaultCode> = active_faults.iter().map(|(code, _)| *code).collect();
        let response = arbitrate(&active_set, &self.policies);
        let isolation: BTreeSet<Isolation> = active_faults
            .iter()
            .filter_map(|(code, subject)| self.policy(*code).map(|p| p.isolation.resolve(*subject)))
            .filter(|i| !matches!(i, Isolation::None))
            .collect();
        let requires_power_cycle = active_faults.iter().any(|(code, subject)| {
            matches!(self.latch_state(*code, *subject), LatchState::AwaitingPowerCycle { .. })
                || self.policy(*code).is_some_and(|p| matches!(p.latch, LatchMode::PowerCycle))
        });
        FaultDecision { response, active_set, active_faults, isolation, requires_power_cycle }
    }

    /// Attempt a reset (Axiom A3).
    ///
    /// # ⚠ Safety-relevant path
    /// Accepting a reset clears latches. It does **not** re-arm the machine, and it
    /// does not change the fact that software cannot read this machine's E-stop: an
    /// operator clearing a fault is standing next to a gantry that software can stop only
    /// while it is working, and whose button it cannot see.
    pub fn apply_reset(
        &mut self,
        request: &ResetRequest,
        current_cycle: CycleStamp,
        actual_machine_state: MachineState,
        actual_safety_state: SafetyState,
    ) -> ResetOutcome {
        let age = current_cycle.cycles_since(request.cycle);
        if age > RESET_MAX_AGE_CYCLES {
            return ResetOutcome::Refused { reason: ResetRefusal::Stale { age_cycles: age } };
        }
        if request.observed_machine_state != actual_machine_state {
            return ResetOutcome::Refused {
                reason: ResetRefusal::ObservationMismatch {
                    observed: request.observed_machine_state,
                    actual: actual_machine_state,
                },
            };
        }
        if actual_machine_state != MachineState::Faulted {
            return ResetOutcome::Refused {
                reason: ResetRefusal::MachineNotFaulted { actual: actual_machine_state },
            };
        }
        if matches!(actual_safety_state, SafetyState::HardwareEstopAsserted | SafetyState::LinkLost)
        {
            return ResetOutcome::Refused {
                reason: ResetRefusal::SafetyStateBlocks { actual: actual_safety_state },
            };
        }

        let held = self.active_faults();
        if held.is_empty() {
            return ResetOutcome::Refused { reason: ResetRefusal::NothingLatched };
        }

        let mut cleared = Vec::new();
        let mut still_latched = Vec::new();
        for (code, subject) in held {
            let state = self.latch_state(code, subject);
            // An unknown code defaults to the strictest authority, not the loosest.
            let required = self.policy(code).map_or(ResetAuthority::Maintenance, |p| p.reset);

            if matches!(state, LatchState::AwaitingPowerCycle { .. })
                || required == ResetAuthority::PowerCycleOnly
            {
                still_latched.push((code, subject, LatchSurvivalReason::RequiresPowerCycle));
                continue;
            }
            if !request.authorization.satisfies(required) {
                still_latched.push((code, subject, LatchSurvivalReason::InsufficientAuthorization));
                continue;
            }
            match state {
                // The condition is still present. This is the case operators find
                // surprising and it is exactly right: you cannot reset a fault whose
                // cause is still happening.
                LatchState::Active { .. } => {
                    still_latched.push((code, subject, LatchSurvivalReason::ConditionStillPresent));
                }
                LatchState::HeldConditionCleared { .. } => {
                    self.latches.insert((code, subject), LatchState::Inactive);
                    cleared.push((code, subject));
                }
                LatchState::Inactive | LatchState::AwaitingPowerCycle { .. } => {}
            }
        }

        if cleared.is_empty() {
            let mut condition_still_present = Vec::new();
            let mut require_power_cycle = Vec::new();
            let mut require_higher_authorization = Vec::new();
            for (code, subject, why) in &still_latched {
                match why {
                    LatchSurvivalReason::ConditionStillPresent => {
                        condition_still_present.push((*code, *subject));
                    }
                    LatchSurvivalReason::RequiresPowerCycle => {
                        require_power_cycle.push((*code, *subject));
                    }
                    LatchSurvivalReason::InsufficientAuthorization => {
                        require_higher_authorization.push((*code, *subject));
                    }
                }
            }
            return ResetOutcome::Refused {
                reason: ResetRefusal::NothingClearable {
                    condition_still_present,
                    require_power_cycle,
                    require_higher_authorization,
                },
            };
        }

        ResetOutcome::Accepted { cleared, still_latched }
    }

    /// Clear latches that survive only until a power cycle. Call from the `Boot`
    /// transition, never from a reset path.
    pub fn power_cycle(&mut self) {
        self.latches.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MACHINE: FaultSubject = FaultSubject::Machine;

    fn engine() -> FaultEngine {
        FaultEngine::with_default_policy()
    }

    fn reset_request(level: AuthorizationLevel, cycle: CycleStamp) -> ResetRequest {
        ResetRequest {
            operator_id: "op-1".into(),
            authorization: level,
            cycle,
            at: WallClock::from_unix_millis(1_700_000_000_000),
            observed_machine_state: MachineState::Faulted,
            observed_safety_state: SafetyState::SoftwareOnly,
        }
    }

    #[test]
    fn every_fault_code_has_exactly_one_policy_row() {
        let table = default_policy_table();
        for code in FaultCode::ALL {
            let rows: Vec<_> = table.iter().filter(|p| p.code == code).collect();
            assert_eq!(rows.len(), 1, "{code:?} must have exactly one policy row");
        }
        assert_eq!(table.len(), FaultCode::ALL.len());
    }

    #[test]
    fn fault_code_numbers_are_unique() {
        let mut seen = BTreeSet::new();
        for code in FaultCode::ALL {
            assert!(seen.insert(code.number()), "duplicate wire number for {code:?}");
        }
    }

    #[test]
    fn policy_fingerprint_changes_when_a_severity_changes() {
        let table = default_policy_table();
        let before = policy_table_fingerprint(&table);
        let mut mutated = table.clone();
        if let Some(row) = mutated.iter_mut().find(|p| p.code == FaultCode::VacuumDrop) {
            row.severity = Severity::Warning;
            row.response = FaultResponse::LogOnly;
        }
        assert_ne!(before, policy_table_fingerprint(&mutated));
    }

    #[test]
    fn fingerprint_is_order_independent() {
        let table = default_policy_table();
        let mut reversed = table.clone();
        reversed.reverse();
        assert_eq!(policy_table_fingerprint(&table), policy_table_fingerprint(&reversed));
    }

    #[test]
    fn arbitration_is_not_max_severity_for_link_loss_plus_vacuum_drop() {
        let table = default_policy_table();
        // Individually, VacuumDrop is a ControlledStop.
        let alone: BTreeSet<_> = [FaultCode::VacuumDrop].into_iter().collect();
        assert_eq!(arbitrate(&alone, &table), FaultResponse::ControlledStop);
        // Together with LinkTimeout, the *combination* escalates.
        let both: BTreeSet<_> =
            [FaultCode::VacuumDrop, FaultCode::LinkTimeout].into_iter().collect();
        assert_eq!(arbitrate(&both, &table), FaultResponse::ImmediateStop);
    }

    #[test]
    fn arbitration_escalates_following_error_plus_degraded_vision() {
        let table = default_policy_table();
        let vision: BTreeSet<_> = [FaultCode::VisionAlignmentLowConfidence].into_iter().collect();
        assert_eq!(arbitrate(&vision, &table), FaultResponse::RestrictToDegradedMode);
        let follow: BTreeSet<_> = [FaultCode::AxisFollowingError].into_iter().collect();
        assert_eq!(arbitrate(&follow, &table), FaultResponse::ControlledStop);
        let both: BTreeSet<_> =
            [FaultCode::AxisFollowingError, FaultCode::VisionAlignmentLowConfidence]
                .into_iter()
                .collect();
        assert_eq!(arbitrate(&both, &table), FaultResponse::ImmediateStop);
    }

    #[test]
    fn empty_set_is_log_only_not_a_panic() {
        assert_eq!(arbitrate(&BTreeSet::new(), &default_policy_table()), FaultResponse::LogOnly);
    }

    #[test]
    fn a_healthy_sensor_does_not_clear_a_manual_reset_latch() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(10)));
        assert!(matches!(e.latch_state(FaultCode::VacuumDrop, MACHINE), LatchState::Active { .. }));
        // Vacuum comes back. Axiom A3: the machine still has no right to run.
        e.observe_cleared(FaultCode::VacuumDrop, MACHINE, CycleStamp(11));
        assert!(matches!(
            e.latch_state(FaultCode::VacuumDrop, MACHINE),
            LatchState::HeldConditionCleared { .. }
        ));
        assert!(e.active_set().contains(&FaultCode::VacuumDrop));
    }

    #[test]
    fn transient_faults_clear_themselves() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::FrameCorrupt, CycleStamp(1)));
        e.observe_cleared(FaultCode::FrameCorrupt, MACHINE, CycleStamp(2));
        assert_eq!(e.latch_state(FaultCode::FrameCorrupt, MACHINE), LatchState::Inactive);
    }

    #[test]
    fn cycle_latched_faults_survive_their_own_cycle_then_clear() {
        let mut e = engine();
        e.observe_active(FaultEvent {
            code: FaultCode::VisionAlignmentLowConfidence,
            subject: FaultSubject::Vision,
            cycle: CycleStamp(5),
        });
        e.observe_cleared(
            FaultCode::VisionAlignmentLowConfidence,
            FaultSubject::Vision,
            CycleStamp(5),
        );
        e.end_of_cycle(CycleStamp(5));
        assert!(
            e.active_set().contains(&FaultCode::VisionAlignmentLowConfidence),
            "must not clear within the same cycle it cleared in"
        );
        e.end_of_cycle(CycleStamp(6));
        assert!(!e.active_set().contains(&FaultCode::VisionAlignmentLowConfidence));
    }

    #[test]
    fn recurring_condition_keeps_its_original_onset_cycle() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(10)));
        e.observe_cleared(FaultCode::VacuumDrop, MACHINE, CycleStamp(11));
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(12)));
        assert_eq!(
            e.latch_state(FaultCode::VacuumDrop, MACHINE),
            LatchState::Active { since: CycleStamp(10) }
        );
    }

    #[test]
    fn two_axes_latch_independently() {
        let mut e = engine();
        e.observe_active(FaultEvent::axis(FaultCode::AxisFollowingError, AxisId::X, CycleStamp(1)));
        e.observe_active(FaultEvent::axis(FaultCode::AxisFollowingError, AxisId::Y, CycleStamp(1)));
        e.observe_cleared(
            FaultCode::AxisFollowingError,
            FaultSubject::Axis(AxisId::X),
            CycleStamp(2),
        );
        assert!(matches!(
            e.latch_state(FaultCode::AxisFollowingError, FaultSubject::Axis(AxisId::X)),
            LatchState::HeldConditionCleared { .. }
        ));
        assert!(
            matches!(
                e.latch_state(FaultCode::AxisFollowingError, FaultSubject::Axis(AxisId::Y)),
                LatchState::Active { .. }
            ),
            "clearing X must not clear Y"
        );
        let d = e.decide();
        assert!(d.isolation.contains(&Isolation::Axis(AxisId::X)));
        assert!(d.isolation.contains(&Isolation::Axis(AxisId::Y)));
    }

    #[test]
    fn a_subject_axis_rule_with_a_non_axis_subject_quarantines_everything() {
        // Conservative fallback: a rule that meant to isolate something must never
        // end up isolating nothing.
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::AxisFollowingError, CycleStamp(1)));
        assert!(e.decide().isolation.contains(&Isolation::WholeMachine));
    }

    #[test]
    fn reset_refuses_while_the_condition_is_still_present() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(10)));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Operator, CycleStamp(11)),
            CycleStamp(11),
            MachineState::Faulted,
            SafetyState::SoftwareOnly,
        );
        match out {
            ResetOutcome::Refused {
                reason: ResetRefusal::NothingClearable { condition_still_present, .. },
            } => assert_eq!(condition_still_present, vec![(FaultCode::VacuumDrop, MACHINE)]),
            other => panic!("expected refusal, got {other:?}"),
        }
    }

    #[test]
    fn reset_clears_a_held_latch_but_does_not_re_arm() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(10)));
        e.observe_cleared(FaultCode::VacuumDrop, MACHINE, CycleStamp(11));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Operator, CycleStamp(12)),
            CycleStamp(12),
            MachineState::Faulted,
            SafetyState::SoftwareOnly,
        );
        assert!(matches!(out, ResetOutcome::Accepted { .. }));
        assert_eq!(e.latch_state(FaultCode::VacuumDrop, MACHINE), LatchState::Inactive);
        // A3: clearing the latch is not permission to run. The machine is still
        // Faulted; only machine_state::transition can change that, and only to SafeIdle.
    }

    #[test]
    fn operator_authorization_cannot_clear_a_maintenance_fault() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::UnexpectedLimitSwitch, CycleStamp(1)));
        e.observe_cleared(FaultCode::UnexpectedLimitSwitch, MACHINE, CycleStamp(2));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Operator, CycleStamp(3)),
            CycleStamp(3),
            MachineState::Faulted,
            SafetyState::SoftwareOnly,
        );
        match out {
            ResetOutcome::Refused {
                reason: ResetRefusal::NothingClearable { require_higher_authorization, .. },
            } => assert_eq!(
                require_higher_authorization,
                vec![(FaultCode::UnexpectedLimitSwitch, MACHINE)]
            ),
            other => panic!("expected refusal, got {other:?}"),
        }
        // Maintenance can.
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Maintenance, CycleStamp(3)),
            CycleStamp(3),
            MachineState::Faulted,
            SafetyState::SoftwareOnly,
        );
        assert!(matches!(out, ResetOutcome::Accepted { .. }));
    }

    #[test]
    fn a_power_cycle_fault_is_never_reset_by_software() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::HardwareEstop, CycleStamp(1)));
        e.observe_cleared(FaultCode::HardwareEstop, MACHINE, CycleStamp(2));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Maintenance, CycleStamp(3)),
            CycleStamp(3),
            MachineState::Faulted,
            SafetyState::SoftwareOnly,
        );
        match out {
            ResetOutcome::Refused {
                reason: ResetRefusal::NothingClearable { require_power_cycle, .. },
            } => assert_eq!(require_power_cycle, vec![(FaultCode::HardwareEstop, MACHINE)]),
            other => panic!("expected refusal, got {other:?}"),
        }
        e.power_cycle();
        assert_eq!(e.latch_state(FaultCode::HardwareEstop, MACHINE), LatchState::Inactive);
    }

    #[test]
    fn a_stale_reset_request_is_refused() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(1)));
        e.observe_cleared(FaultCode::VacuumDrop, MACHINE, CycleStamp(2));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Operator, CycleStamp(2)),
            CycleStamp(2 + RESET_MAX_AGE_CYCLES + 1),
            MachineState::Faulted,
            SafetyState::SoftwareOnly,
        );
        assert!(matches!(out, ResetOutcome::Refused { reason: ResetRefusal::Stale { .. } }));
    }

    #[test]
    fn reset_is_refused_while_the_link_is_down() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::LinkTimeout, CycleStamp(1)));
        e.observe_cleared(FaultCode::LinkTimeout, MACHINE, CycleStamp(2));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Operator, CycleStamp(3)),
            CycleStamp(3),
            MachineState::Faulted,
            SafetyState::LinkLost,
        );
        assert!(matches!(
            out,
            ResetOutcome::Refused { reason: ResetRefusal::SafetyStateBlocks { .. } }
        ));
    }

    #[test]
    fn reset_is_refused_when_the_operators_view_is_out_of_date() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(1)));
        e.observe_cleared(FaultCode::VacuumDrop, MACHINE, CycleStamp(2));
        let out = e.apply_reset(
            &reset_request(AuthorizationLevel::Operator, CycleStamp(3)),
            CycleStamp(3),
            MachineState::SafeIdle,
            SafetyState::SoftwareOnly,
        );
        assert!(matches!(
            out,
            ResetOutcome::Refused { reason: ResetRefusal::ObservationMismatch { .. } }
        ));
    }

    #[test]
    fn decision_reports_isolation_scopes() {
        let mut e = engine();
        e.observe_active(FaultEvent::machine(FaultCode::VacuumDrop, CycleStamp(1)));
        let d = e.decide();
        assert!(d.isolation.contains(&Isolation::PickPath));
        assert!(!d.requires_power_cycle);

        e.observe_active(FaultEvent::machine(FaultCode::HardwareEstop, CycleStamp(1)));
        let d = e.decide();
        assert!(d.requires_power_cycle);
        assert_eq!(d.response, FaultResponse::ImmediateStop);
    }

    #[test]
    fn an_unknown_code_is_latched_rather_than_swallowed() {
        // An engine with an empty policy table: every code is unknown.
        let mut e = FaultEngine::new(Vec::new());
        e.observe_active(FaultEvent::machine(FaultCode::FeederJam, CycleStamp(1)));
        assert!(e.active_set().contains(&FaultCode::FeederJam));
        e.observe_cleared(FaultCode::FeederJam, MACHINE, CycleStamp(2));
        assert!(
            e.active_set().contains(&FaultCode::FeederJam),
            "an unknown fault must not clear itself"
        );
    }

    #[test]
    fn following_error_is_flagged_as_needing_feedback() {
        assert!(FaultCode::AxisFollowingError.requires_position_feedback());
        assert!(!FaultCode::VacuumDrop.requires_position_feedback());
    }
}
