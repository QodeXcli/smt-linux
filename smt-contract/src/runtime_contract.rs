//! RuntimeContract (ARCH-SMT-3.1 §3), adapted to a framed link — serial or UDP.
//!
//! The link proof ([`LinkProof`]) is transport-agnostic: the contract judges the link
//! on timeout / round-trip / corruption / gaps, none of which is serial-specific, and
//! [`LinkTransport`] records which transport a given proof was actually measured over.
//! The live machine's link is UDP (`docs/udp-protocol.md`); the baud-rate reasoning in
//! the note below is retained as historical context for the serial path, not as a
//! statement about the current transport.
//!
//! A structured proof object produced every cycle. Never a single bool, and never
//! optimistic: **a proof that was not produced is `Invalid`, not valid-by-default.**
//! That is why every field of [`ProofBundle`] is a [`Proof<T>`] rather than a bare
//! value — a subsystem that failed to run this cycle cannot silently contribute
//! "fine" to the aggregate.
//!
//! [`LinkProof`] replaces the original document's `EthercatProof`. It answers
//! the questions that actually matter for a UART link to an MCU: is the link alive,
//! are frames arriving without corruption or reordering, and — critically — what is
//! the *measured* round-trip rate on this link today, so the rest of the system plans
//! motion against reality rather than a number from a document written for different
//! hardware.
//!
//! # Why there is no 4 kHz here
//!
//! The original architecture assumed a 4 kHz (250 µs) EtherCAT cycle. At 115200 baud,
//! 8-N-1, one byte costs 10 bits ≈ 86.8 µs on the wire. A minimal legacy frame
//! (2 header + 1 command + 1 axis + payload + 1 checksum + 2 trailer) is at least
//! 7 bytes even with an empty payload, so ≈ 608 µs one-way and ≈ 1.2 ms for a
//! command/response pair *before* any host scheduling, MCU turnaround or OS latency.
//! A 250 µs host↔MCU cycle is not slow on this link, it is arithmetically impossible.
//!
//! The architecture that follows from that: the axis control loop lives **on the
//! MCU**, running as fast as the MCU can, and the host streams trajectory checkpoints
//! ahead of time into a firmware-side buffer (the Grbl / LinuxCNC pattern). The host
//! cycle rate is then a planning-and-supervision rate, not a servo rate.
//! [`LinkProof::measured_round_trip`] must be populated from real measurement,
//! never from the arithmetic above — that arithmetic gives a floor, not a prediction.

use crate::physical_parameter::AxisId;
use crate::safety_state::{SafetyResidual, SafetySnapshot};
use crate::time::{CycleStamp, DurationNs, FrameSequence};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// A proof slot. `NotProduced` is not an error state and not a neutral one: it means
/// the subsystem did not report this cycle, which the aggregator treats as
/// [`RuntimeContractState::Invalid`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Proof<T> {
    /// The subsystem produced its proof this cycle.
    Present(T),
    /// The subsystem did not report. Never treated as passing.
    NotProduced,
}

impl<T> Proof<T> {
    /// The value, if present.
    #[must_use]
    pub const fn get(&self) -> Option<&T> {
        match self {
            Proof::Present(v) => Some(v),
            Proof::NotProduced => None,
        }
    }

    /// Whether the proof was produced at all.
    #[must_use]
    pub const fn is_present(&self) -> bool {
        matches!(self, Proof::Present(_))
    }
}

/// Which subsystem failed to report.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum MissingProof {
    /// No link proof this cycle.
    Link,
    /// No motion proof this cycle.
    Motion,
    /// No perception proof this cycle.
    Perception,
    /// No configuration proof this cycle.
    Configuration,
    /// No timing proof this cycle.
    Timing,
    /// No safety proof this cycle.
    Safety,
    /// No evidence proof this cycle.
    Evidence,
}

/// Why the contract is degraded rather than valid.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum DegradationReason {
    /// Frame corruption or sequence gaps observed, but the link is still alive.
    LinkDegraded,
    /// Round-trip latency exceeded the planning budget, so streamed trajectory
    /// checkpoints may not arrive before the firmware buffer drains.
    LinkSlow,
    /// Vision confidence below the acceptance threshold.
    VisionLowConfidence,
    /// The image frame backing the current correction is older than allowed.
    VisionFrameStale,
    /// At least one axis is quarantined (see [`crate::degraded`]).
    AxisQuarantined,
    /// The host supervisory loop overran its declared budget.
    HostCycleOverrun,
    /// Evidence records are backing up; placements are outrunning the archive.
    EvidenceBacklog,
}

/// The aggregate verdict.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RuntimeContractState {
    /// Everything proved healthy. The only state from which `Production` is reachable.
    Valid,
    /// Production may continue under the degraded-mode contract.
    Degraded(DegradationReason),
    /// Production is not permitted.
    Invalid(InvalidReason),
}

impl RuntimeContractState {
    /// Whether this state permits entering or remaining in production.
    #[must_use]
    pub const fn permits_production(self) -> bool {
        matches!(self, RuntimeContractState::Valid)
    }
}

/// Why the contract is invalid.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum InvalidReason {
    /// A subsystem did not report this cycle.
    ProofMissing(MissingProof),
    /// No valid frame within the link timeout.
    LinkTimeout,
    /// The running profile is not the frozen one.
    ProfileMismatch,
    /// The fault policy table in force is not the one the profile froze.
    PolicyTableMismatch,
    /// A calibration artefact is outside its validity window.
    CalibrationInvalid,
    /// A commanded setpoint is outside the axis workspace.
    WorkspaceViolation(AxisId),
    /// The safety layer refuses to permit motion.
    SafetyRefusal,
}

/// The thresholds the contract is evaluated against.
///
/// These are frozen into the machine profile. Hard-coding them inside [`evaluate`]
/// — as the skeleton did with a bare `200.0` — makes them invisible to the profile
/// hash, so a change to the link timeout would not invalidate a qualified profile.
/// That is exactly the silent change Axiom A0 exists to prevent.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct RuntimeContractLimits {
    /// Time without a valid frame after which the link is considered dead.
    pub link_timeout: DurationNs,
    /// Round-trip latency above which the link is too slow to keep the firmware's
    /// trajectory buffer fed, though still alive.
    pub max_round_trip: DurationNs,
    /// Corrupt frames tolerated in the observation window before degrading.
    pub max_corrupt_frames: u64,
    /// Sequence gaps tolerated in the observation window before degrading.
    pub max_sequence_gaps: u64,
    /// Minimum vision alignment confidence, in `[0.0, 1.0]`.
    pub min_alignment_confidence: f64,
    /// Maximum age of the image frame backing a correction.
    pub max_frame_age: DurationNs,
    /// Declared worst-case budget for one host supervisory cycle (Axiom A4). This is
    /// a bound under a stated execution model, not a percentile.
    pub host_cycle_budget: DurationNs,
    /// Unwritten evidence records tolerated before degrading.
    pub max_evidence_backlog: u32,
}

impl RuntimeContractLimits {
    /// A starting point for this machine, to be replaced by measurement.
    ///
    /// Every number here is an engineering estimate, not a measurement, and the
    /// project brief is explicit that the achievable round-trip rate must be measured
    /// rather than assumed. `max_round_trip` of 5 ms is roughly 4× the ~1.2 ms wire
    /// floor computed in the module docs, leaving room for host scheduling; confirm
    /// it against the real link before this governs production.
    #[must_use]
    pub const fn provisional() -> Self {
        RuntimeContractLimits {
            link_timeout: DurationNs::from_millis(200),
            max_round_trip: DurationNs::from_millis(5),
            max_corrupt_frames: 0,
            max_sequence_gaps: 0,
            min_alignment_confidence: 0.8,
            max_frame_age: DurationNs::from_millis(100),
            host_cycle_budget: DurationNs::from_millis(10),
            max_evidence_backlog: 8,
        }
    }
}

/// Which physical transport a [`LinkProof`] was measured over. Recorded, not assumed:
/// an evidence record must say which link a board was actually run on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LinkTransport {
    /// RS-232 serial to the STM32F407, at the negotiated baud. Legacy path.
    Serial {
        /// The baud rate actually negotiated (raising it is an open project item).
        baud: u32,
    },
    /// UDP/Ethernet to the controller — the transport the capture confirmed
    /// (`docs/udp-protocol.md`). ASCII datagrams out to `command_port`, telemetry in
    /// on `status_port`; there is no wire sequence number, so the sequence/gap fields
    /// of [`LinkProof`] are host-side counters, not wire values.
    Udp {
        /// Controller command port (observed: 1000).
        command_port: u16,
        /// Host status/telemetry port (observed: 6666).
        status_port: u16,
    },
}

/// Health of the link to the STM32F407 — serial or UDP (see [`LinkTransport`]). Every
/// field except the transport tag is transport-agnostic; the runtime contract judges
/// the link on timeout / round-trip / corruption / gaps, none of which is serial-specific.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LinkProof {
    /// Last sequence number received from the MCU (host counter on UDP — no wire seq).
    pub last_rx_sequence: FrameSequence,
    /// Last sequence number transmitted to the MCU (host counter on UDP — no wire seq).
    pub last_tx_sequence: FrameSequence,
    /// Time since the last valid (parseable, in-order) frame/datagram was received.
    pub time_since_last_valid_frame: DurationNs,
    /// Measured, not assumed. Populate from real round-trip timing, not from a
    /// theoretical link-rate calculation — the two differ once protocol overhead and
    /// host scheduling are accounted for.
    pub measured_round_trip: DurationNs,
    /// Corrupt/malformed frames or datagrams observed in the current window.
    pub frame_corrupt_count: u64,
    /// Sequence gaps observed in the current window (datagram loss on UDP).
    pub frame_sequence_gap_count: u64,
    /// Which transport this proof was measured over, and its transport-specific facts.
    pub transport: LinkTransport,
}

/// Whether an axis reports measured position back to the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AxisFeedback {
    /// The drive reports encoder position; following error is computable.
    Closed,
    /// No position feedback reaches the host. Following error is **not computable**,
    /// and its absence must never be read as "no following error".
    ///
    /// Whether the R axis belongs here is the open hardware question in the project
    /// brief; until it is answered, treat R as `OpenLoop`, which is the conservative
    /// assumption (it removes a detection claim rather than inventing one).
    OpenLoop,
}

/// Per-axis motion proof.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AxisProof {
    /// Which axis.
    pub axis: AxisId,
    /// Whether this axis has usable position feedback.
    pub feedback: AxisFeedback,
    /// Whether the last commanded setpoint lay inside the axis workspace.
    pub commanded_within_workspace: bool,
    /// Measured minus commanded position, in the axis's own unit.
    ///
    /// `None` means **cannot be determined**, not zero. For an [`AxisFeedback::OpenLoop`]
    /// axis it is always `None`, and any code that treats `None` as "no error" is
    /// claiming a detection capability the hardware does not have.
    pub following_error: Option<f64>,
    /// Whether firmware accepted the last setpoint (its own limit and busy checks).
    pub firmware_accepted_setpoint: bool,
}

impl AxisProof {
    /// Whether a following error above `limit` is proven present.
    ///
    /// Returns `false` for an open-loop axis, because nothing is proven either way —
    /// call [`AxisProof::following_error_is_observable`] if you need to distinguish
    /// "within limits" from "unknowable".
    #[must_use]
    pub fn following_error_exceeds(&self, limit: f64) -> bool {
        self.following_error.is_some_and(|e| e.abs() > limit)
    }

    /// Whether this axis can report a following error at all.
    #[must_use]
    pub const fn following_error_is_observable(&self) -> bool {
        matches!(self.feedback, AxisFeedback::Closed)
    }
}

/// Motion proof across all four axes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MotionProof {
    /// One proof per axis. Ordered as [`AxisId::ALL`].
    pub axes: Vec<AxisProof>,
    /// Axes currently quarantined, from [`crate::degraded::QuarantineSet`].
    pub quarantined_axes: BTreeSet<AxisId>,
}

impl MotionProof {
    /// The first axis whose commanded setpoint left its workspace, if any.
    #[must_use]
    pub fn workspace_violation(&self) -> Option<AxisId> {
        self.axes.iter().find(|a| !a.commanded_within_workspace).map(|a| a.axis)
    }
}

/// Vision proof.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct PerceptionProof {
    /// Age of the image frame backing the current correction.
    pub frame_age: DurationNs,
    /// Alignment confidence in `[0.0, 1.0]`, as reported by the Halcon matcher.
    pub alignment_confidence: f64,
    /// Whether a correction is being consumed this cycle at all. When no placement is
    /// in flight, vision health is informational rather than blocking.
    pub correction_in_use: bool,
}

/// Configuration proof: is the software running what the profile froze?
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigurationProof {
    /// Whether the loaded profile hash matches the frozen one.
    pub profile_hash_matches: bool,
    /// Whether the fault policy table in force matches the fingerprint the profile
    /// froze (see [`crate::fault::policy_table_fingerprint`]).
    pub policy_fingerprint_matches: bool,
    /// Whether every calibration artefact is inside its validity window.
    pub calibration_within_validity: bool,
}

/// Timing proof (Axiom A4: determinism over percentiles).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TimingProof {
    /// How long the previous supervisory cycle took.
    pub last_cycle_duration: DurationNs,
    /// Overruns of [`RuntimeContractLimits::host_cycle_budget`] in the current window.
    pub overruns_in_window: u32,
    /// The worst cycle observed in the current window. Evidence, not the bound — the
    /// bound is the declared budget in the limits.
    pub worst_cycle_in_window: DurationNs,
}

/// Safety proof for the cycle.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SafetyProof {
    /// The safety snapshot for this cycle.
    pub snapshot: SafetySnapshot,
    /// The residuals the operator has acknowledged. **If this does not cover
    /// [`SafetySnapshot::residuals`], the contract is invalid**: nobody has told the
    /// operator that the machine they are standing next to has no E-stop.
    pub acknowledged_residuals: Vec<SafetyResidual>,
}

impl SafetyProof {
    /// Residuals that are active but unacknowledged.
    #[must_use]
    pub fn unacknowledged(&self) -> Vec<SafetyResidual> {
        self.snapshot
            .residuals()
            .into_iter()
            .filter(|r| !self.acknowledged_residuals.contains(r))
            .collect()
    }
}

/// Evidence proof (Axiom A7: evidence is a product feature).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct EvidenceProof {
    /// Placement records produced but not yet durably persisted.
    pub pending_records: u32,
    /// Whether the last attempted write succeeded.
    pub last_write_succeeded: bool,
}

/// Everything the aggregator needs. Each slot may be absent.
#[derive(Debug, Clone, PartialEq)]
pub struct ProofBundle {
    /// Serial link health.
    pub link: Proof<LinkProof>,
    /// Motion health.
    pub motion: Proof<MotionProof>,
    /// Vision health.
    pub perception: Proof<PerceptionProof>,
    /// Configuration identity.
    pub configuration: Proof<ConfigurationProof>,
    /// Timing.
    pub timing: Proof<TimingProof>,
    /// Safety.
    pub safety: Proof<SafetyProof>,
    /// Evidence.
    pub evidence: Proof<EvidenceProof>,
}

impl ProofBundle {
    /// A bundle in which nothing has been produced. The honest starting point for a
    /// cycle: subsystems fill their slot as they report.
    #[must_use]
    pub const fn nothing_produced() -> Self {
        ProofBundle {
            link: Proof::NotProduced,
            motion: Proof::NotProduced,
            perception: Proof::NotProduced,
            configuration: Proof::NotProduced,
            timing: Proof::NotProduced,
            safety: Proof::NotProduced,
            evidence: Proof::NotProduced,
        }
    }
}

/// The per-cycle contract object.
#[derive(Debug, Clone, PartialEq)]
pub struct RuntimeContract {
    /// The cycle this contract describes.
    pub cycle: CycleStamp,
    /// The proofs it was computed from, retained so an evidence record can carry the
    /// inputs to the verdict and not just the verdict.
    pub proofs: ProofBundle,
    /// The verdict.
    pub state: RuntimeContractState,
}

impl RuntimeContract {
    /// Evaluate a bundle into a contract.
    #[must_use]
    pub fn evaluate(
        cycle: CycleStamp,
        proofs: ProofBundle,
        limits: &RuntimeContractLimits,
    ) -> Self {
        let state = evaluate(&proofs, limits);
        RuntimeContract { cycle, proofs, state }
    }
}

/// The aggregator. It composes proofs; it does not invent health.
///
/// Order matters and is deliberate: missing proofs first (we know nothing), then
/// hard invalidators (we know something is wrong), then degradations (we know
/// something is worse than ideal). Checking degradations first would let a degraded
/// verdict mask an invalid one.
///
/// # ⚠ Safety-relevant path
/// An unacknowledged safety residual makes the contract invalid. On this machine the
/// standing residual is the absent hardware E-stop, so in practice production cannot
/// start until someone has been shown, and accepted, that the only stop available is
/// a software one.
#[must_use]
pub fn evaluate(proofs: &ProofBundle, limits: &RuntimeContractLimits) -> RuntimeContractState {
    use InvalidReason as Bad;
    use RuntimeContractState as S;

    // --- 1. Nothing may be assumed about a subsystem that did not report. --------
    let (
        Some(link),
        Some(motion),
        Some(perception),
        Some(config),
        Some(timing),
        Some(safety),
        Some(evidence),
    ) = (
        proofs.link.get(),
        proofs.motion.get(),
        proofs.perception.get(),
        proofs.configuration.get(),
        proofs.timing.get(),
        proofs.safety.get(),
        proofs.evidence.get(),
    )
    else {
        let missing = if !proofs.link.is_present() {
            MissingProof::Link
        } else if !proofs.motion.is_present() {
            MissingProof::Motion
        } else if !proofs.perception.is_present() {
            MissingProof::Perception
        } else if !proofs.configuration.is_present() {
            MissingProof::Configuration
        } else if !proofs.timing.is_present() {
            MissingProof::Timing
        } else if !proofs.safety.is_present() {
            MissingProof::Safety
        } else {
            MissingProof::Evidence
        };
        return S::Invalid(Bad::ProofMissing(missing));
    };

    // --- 2. Hard invalidators. ---------------------------------------------------
    if !config.profile_hash_matches {
        return S::Invalid(Bad::ProfileMismatch);
    }
    if !config.policy_fingerprint_matches {
        return S::Invalid(Bad::PolicyTableMismatch);
    }
    if !config.calibration_within_validity {
        return S::Invalid(Bad::CalibrationInvalid);
    }
    if link.time_since_last_valid_frame > limits.link_timeout {
        return S::Invalid(Bad::LinkTimeout);
    }
    if let Some(axis) = motion.workspace_violation() {
        return S::Invalid(Bad::WorkspaceViolation(axis));
    }
    // ⚠ No hardware E-stop exists on this machine. The least this software can do is
    // refuse to run until a named person has been shown that.
    if !safety.unacknowledged().is_empty() {
        return S::Invalid(Bad::SafetyRefusal);
    }
    if !matches!(
        safety.snapshot.state,
        crate::safety_state::SafetyState::SoftwareOnly
            | crate::safety_state::SafetyState::HardwareEstopPresent
    ) {
        return S::Invalid(Bad::SafetyRefusal);
    }
    if !evidence.last_write_succeeded {
        // Axiom A7: a placement whose provenance was not recorded is not qualifiable.
        return S::Invalid(Bad::SafetyRefusal);
    }

    // --- 3. Degradations, most severe first. -------------------------------------
    if !motion.quarantined_axes.is_empty() {
        return S::Degraded(DegradationReason::AxisQuarantined);
    }
    if timing.overruns_in_window > 0 {
        return S::Degraded(DegradationReason::HostCycleOverrun);
    }
    if perception.correction_in_use {
        if perception.frame_age > limits.max_frame_age {
            return S::Degraded(DegradationReason::VisionFrameStale);
        }
        if perception.alignment_confidence < limits.min_alignment_confidence {
            return S::Degraded(DegradationReason::VisionLowConfidence);
        }
    }
    if link.measured_round_trip > limits.max_round_trip {
        return S::Degraded(DegradationReason::LinkSlow);
    }
    if link.frame_corrupt_count > limits.max_corrupt_frames
        || link.frame_sequence_gap_count > limits.max_sequence_gaps
    {
        return S::Degraded(DegradationReason::LinkDegraded);
    }
    if evidence.pending_records > limits.max_evidence_backlog {
        return S::Degraded(DegradationReason::EvidenceBacklog);
    }

    S::Valid
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::safety_state::SafetyState;

    fn healthy_bundle() -> ProofBundle {
        let snapshot = SafetySnapshot::as_built(CycleStamp(1));
        let acknowledged = snapshot.residuals();
        ProofBundle {
            link: Proof::Present(LinkProof {
                last_rx_sequence: FrameSequence(10),
                last_tx_sequence: FrameSequence(10),
                time_since_last_valid_frame: DurationNs::from_millis(2),
                measured_round_trip: DurationNs::from_millis(3),
                frame_corrupt_count: 0,
                frame_sequence_gap_count: 0,
                transport: LinkTransport::Serial { baud: 115_200 },
            }),
            motion: Proof::Present(MotionProof {
                axes: AxisId::ALL
                    .iter()
                    .map(|axis| AxisProof {
                        axis: *axis,
                        feedback: if *axis == AxisId::R {
                            AxisFeedback::OpenLoop
                        } else {
                            AxisFeedback::Closed
                        },
                        commanded_within_workspace: true,
                        following_error: if *axis == AxisId::R { None } else { Some(0.001) },
                        firmware_accepted_setpoint: true,
                    })
                    .collect(),
                quarantined_axes: BTreeSet::new(),
            }),
            perception: Proof::Present(PerceptionProof {
                frame_age: DurationNs::from_millis(20),
                alignment_confidence: 0.97,
                correction_in_use: true,
            }),
            configuration: Proof::Present(ConfigurationProof {
                profile_hash_matches: true,
                policy_fingerprint_matches: true,
                calibration_within_validity: true,
            }),
            timing: Proof::Present(TimingProof {
                last_cycle_duration: DurationNs::from_millis(4),
                overruns_in_window: 0,
                worst_cycle_in_window: DurationNs::from_millis(7),
            }),
            safety: Proof::Present(SafetyProof { snapshot, acknowledged_residuals: acknowledged }),
            evidence: Proof::Present(EvidenceProof {
                pending_records: 0,
                last_write_succeeded: true,
            }),
        }
    }

    #[test]
    fn a_healthy_bundle_is_valid() {
        let limits = RuntimeContractLimits::provisional();
        assert_eq!(evaluate(&healthy_bundle(), &limits), RuntimeContractState::Valid);
    }

    #[test]
    fn a_missing_proof_is_invalid_never_valid_by_default() {
        let limits = RuntimeContractLimits::provisional();
        assert_eq!(
            evaluate(&ProofBundle::nothing_produced(), &limits),
            RuntimeContractState::Invalid(InvalidReason::ProofMissing(MissingProof::Link))
        );

        let mut b = healthy_bundle();
        b.safety = Proof::NotProduced;
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::ProofMissing(MissingProof::Safety))
        );
    }

    #[test]
    fn unacknowledged_safety_residuals_block_production() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(safety) = &mut b.safety {
            safety.acknowledged_residuals.clear();
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::SafetyRefusal)
        );
    }

    #[test]
    fn a_profile_mismatch_outranks_every_degradation() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(config) = &mut b.configuration {
            config.profile_hash_matches = false;
        }
        if let Proof::Present(motion) = &mut b.motion {
            motion.quarantined_axes.insert(AxisId::X);
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::ProfileMismatch),
            "an invalid contract must not be masked by a degradation"
        );
    }

    #[test]
    fn a_policy_table_change_invalidates_the_contract() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(config) = &mut b.configuration {
            config.policy_fingerprint_matches = false;
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::PolicyTableMismatch)
        );
    }

    #[test]
    fn link_timeout_uses_the_frozen_limit_not_a_hard_coded_constant() {
        let mut limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(link) = &mut b.link {
            link.time_since_last_valid_frame = DurationNs::from_millis(150);
        }
        assert_eq!(evaluate(&b, &limits), RuntimeContractState::Valid);
        limits.link_timeout = DurationNs::from_millis(100);
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::LinkTimeout)
        );
    }

    #[test]
    fn a_slow_link_degrades_rather_than_invalidates() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(link) = &mut b.link {
            link.measured_round_trip = DurationNs::from_millis(40);
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Degraded(DegradationReason::LinkSlow)
        );
    }

    #[test]
    fn vision_health_only_blocks_when_a_correction_is_actually_used() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(p) = &mut b.perception {
            p.alignment_confidence = 0.1;
            p.correction_in_use = false;
        }
        assert_eq!(evaluate(&b, &limits), RuntimeContractState::Valid);

        if let Proof::Present(p) = &mut b.perception {
            p.correction_in_use = true;
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Degraded(DegradationReason::VisionLowConfidence)
        );
    }

    #[test]
    fn a_workspace_violation_names_the_axis() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(m) = &mut b.motion {
            if let Some(a) = m.axes.iter_mut().find(|a| a.axis == AxisId::Y) {
                a.commanded_within_workspace = false;
            }
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::WorkspaceViolation(AxisId::Y))
        );
    }

    #[test]
    fn an_open_loop_axis_reports_unknown_not_zero_following_error() {
        let b = healthy_bundle();
        let motion = b.motion.get().expect("present");
        let r = motion.axes.iter().find(|a| a.axis == AxisId::R).expect("R axis proof");
        assert!(!r.following_error_is_observable());
        assert_eq!(r.following_error, None);
        // "Does not exceed the limit" is false, because nothing is proven either way.
        assert!(!r.following_error_exceeds(0.0001));

        let x = motion.axes.iter().find(|a| a.axis == AxisId::X).expect("X axis proof");
        assert!(x.following_error_is_observable());
        assert!(x.following_error_exceeds(0.0001));
    }

    #[test]
    fn a_lost_link_state_is_a_safety_refusal() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(s) = &mut b.safety {
            s.snapshot.state = SafetyState::LinkLost;
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::SafetyRefusal)
        );
    }

    #[test]
    fn an_evidence_write_failure_stops_production() {
        let limits = RuntimeContractLimits::provisional();
        let mut b = healthy_bundle();
        if let Proof::Present(e) = &mut b.evidence {
            e.last_write_succeeded = false;
        }
        assert_eq!(
            evaluate(&b, &limits),
            RuntimeContractState::Invalid(InvalidReason::SafetyRefusal)
        );
    }

    #[test]
    fn only_valid_permits_production() {
        assert!(RuntimeContractState::Valid.permits_production());
        assert!(
            !RuntimeContractState::Degraded(DegradationReason::LinkSlow).permits_production()
        );
        assert!(!RuntimeContractState::Invalid(InvalidReason::LinkTimeout).permits_production());
    }
}
