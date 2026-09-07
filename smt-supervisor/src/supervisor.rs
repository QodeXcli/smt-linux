//! The supervisory loop.
//!
//! One [`Supervisor::cycle`] call is one supervisory iteration: it composes the runtime
//! contract, the fault engine, the quarantine set, the machine-state guards and the
//! evidence hook into a single decision. It is the outermost point of the dependency
//! graph (Axiom A8) and the single place that commands a state transition (Axiom A1).
//!
//! # ⚠ Safety-relevant module
//!
//! This is where "stop" is decided. A stopping fault response drives the machine to
//! `Faulted` in the same cycle it is detected, before any operator command is honoured.
//! But every stop it issues is still software over a link; the supervisor makes the
//! *decision*, and cannot make the gantry obey if the link or firmware has failed. The
//! machine's E-stop can (`smt_contract::safety_state`), but only when a person presses
//! it. So the supervisor refuses to arm until the standing residuals — single-channel
//! wiring, no EDM, no guard interlock — are acknowledged.

use crate::command::{CommandOutcome, OperatorCommand, RefusalReason};
use crate::fault_map::faults_from_contract;
use smt_contract::degraded::{Quarantine, QuarantineSet, RecoveryCondition};
use smt_contract::fault::{
    FaultCode, FaultDecision, FaultEngine, FaultEvent, FaultPolicy, FaultResponse, FaultSubject,
    Isolation, ResetOutcome,
};
use smt_contract::machine_state::{
    transition, GuardFailure, MachineState, TransitionContext, TransitionError,
};
use smt_contract::runtime_contract::{
    evaluate, ConfigurationProof, EvidenceProof, LinkProof, MotionProof, PerceptionProof, Proof,
    ProofBundle, RuntimeContractLimits, RuntimeContractState, SafetyProof, TimingProof,
};
use smt_contract::safety_state::{
    ResidualAcknowledgement, SafetyResidual, SafetySnapshot, SafetyState,
};
use smt_contract::time::{CycleStamp, WallClock};
use std::collections::BTreeSet;

/// The raw safety inputs for a cycle. The supervisor owns snapshot construction so the
/// snapshot's cycle always matches the cycle being evaluated — a mismatch would let a
/// stale safety reading authorise arming.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SafetyInputs {
    /// The safety posture.
    pub state: SafetyState,
    /// Whether the controller can read the hardware E-stop input (`true` on this
    /// machine — the button latches it out of operation until released).
    pub hardware_estop_wired: bool,
    /// Whether the vacuum interlock is satisfied.
    pub vacuum_interlock_ok: bool,
    /// Whether all limit switches read as expected.
    pub all_limit_switches_ok: bool,
    /// Whether the R axis has confirmed position feedback.
    pub rotation_feedback_confirmed: bool,
}

impl SafetyInputs {
    /// The as-built machine: a working, readable E-stop, but single-channel, no EDM, no
    /// guard interlock, R feedback unconfirmed. Mirrors
    /// [`smt_contract::safety_state::SafetySnapshot::as_built`], which is the source of
    /// truth for what this machine is.
    #[must_use]
    pub fn as_built() -> Self {
        SafetyInputs {
            state: SafetyState::HardwareEstopPresent,
            hardware_estop_wired: true,
            vacuum_interlock_ok: true,
            all_limit_switches_ok: true,
            rotation_feedback_confirmed: false,
        }
    }
}

/// A fault a subsystem reports for a cycle: a code, its subject, and whether the
/// condition is present (`true`) or has cleared (`false`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReportedFault {
    /// The code.
    pub code: FaultCode,
    /// What it concerns.
    pub subject: FaultSubject,
    /// `true` = the condition is present now; `false` = it has cleared.
    pub present: bool,
}

/// Everything the supervisor needs for one cycle. The caller assembles the subsystem
/// proofs it has (link, motion, perception, config, timing, evidence); the supervisor
/// owns safety and the fault set.
#[derive(Debug, Clone)]
pub struct CycleInputs {
    /// Serial link health this cycle.
    pub link: Proof<LinkProof>,
    /// Motion proof this cycle.
    pub motion: Proof<MotionProof>,
    /// Vision proof this cycle.
    pub perception: Proof<PerceptionProof>,
    /// Configuration identity this cycle.
    pub configuration: Proof<ConfigurationProof>,
    /// Timing this cycle.
    pub timing: Proof<TimingProof>,
    /// Evidence health this cycle.
    pub evidence: Proof<EvidenceProof>,
    /// Raw safety inputs; the supervisor builds the snapshot at the current cycle.
    pub safety: SafetyInputs,
    /// Faults reported by subsystems this cycle.
    pub reported_faults: Vec<ReportedFault>,
    /// Wall-clock time, for the evidence record.
    pub wall_clock: WallClock,
    /// At most one operator command this cycle.
    pub command: OperatorCommand,
}

/// The decision the supervisor reached this cycle.
#[derive(Debug, Clone, PartialEq)]
pub struct CycleOutcome {
    /// The cycle evaluated.
    pub cycle: CycleStamp,
    /// The machine state after the cycle.
    pub machine_state: MachineState,
    /// The runtime contract's verdict.
    pub contract: RuntimeContractState,
    /// The fault engine's decision.
    pub fault_decision: FaultDecision,
    /// Everything currently quarantined.
    pub quarantined: BTreeSet<Isolation>,
    /// What happened to the operator command.
    pub command: CommandOutcome,
    /// Whether a stop was issued this cycle (fault response or operator stop).
    pub stop_issued: bool,
}

/// Configuration fixed at supervisor construction.
#[derive(Debug, Clone)]
pub struct SupervisorConfig {
    /// The runtime-contract thresholds (from the frozen profile).
    pub limits: RuntimeContractLimits,
    /// The fault policy table (from the frozen profile).
    pub policies: Vec<FaultPolicy>,
}

/// The supervisor.
#[derive(Debug, Clone)]
pub struct Supervisor {
    cycle: CycleStamp,
    machine_state: MachineState,
    fault_engine: FaultEngine,
    quarantines: QuarantineSet,
    config: SupervisorConfig,
    acknowledged_residuals: Vec<SafetyResidual>,
    last_acknowledgement: Option<ResidualAcknowledgement>,
    reset_accepted: bool,
    axes_rehomed: bool,
}

impl Supervisor {
    /// A supervisor at power-on: `PowerOff`, no faults, nothing acknowledged.
    #[must_use]
    pub fn new(config: SupervisorConfig) -> Self {
        Supervisor {
            cycle: CycleStamp(0),
            machine_state: MachineState::PowerOff,
            fault_engine: FaultEngine::new(config.policies.clone()),
            quarantines: QuarantineSet::new(),
            config,
            acknowledged_residuals: Vec::new(),
            last_acknowledgement: None,
            reset_accepted: false,
            axes_rehomed: false,
        }
    }

    /// The current machine state.
    #[must_use]
    pub fn machine_state(&self) -> MachineState {
        self.machine_state
    }

    /// The current cycle.
    #[must_use]
    pub fn cycle_stamp(&self) -> CycleStamp {
        self.cycle
    }

    /// Force the startup chain forward one legal step (BOOT, SELF_TEST, …). Startup
    /// transitions have no runtime-contract guard; they are the operator/HMI bringing the
    /// machine up. Returns whether the step was legal.
    ///
    /// Kept separate from `cycle` because bring-up is a distinct phase from the running
    /// supervisory loop.
    pub fn advance_startup(&mut self, to: MachineState) -> bool {
        let ctx = self.transition_context(RuntimeContractState::Valid, self.startup_snapshot());
        match transition(self.machine_state, to, &ctx) {
            Ok(next) => {
                self.machine_state = next;
                true
            }
            Err(_) => false,
        }
    }

    /// Run one supervisory cycle.
    ///
    /// # ⚠ Safety-relevant path
    /// Order is deliberate and safety-load-bearing: the contract is evaluated, faults are
    /// arbitrated, and a stopping response drives the machine to `Faulted` — all before
    /// the operator command is considered. A stop this cycle cannot be overridden by a
    /// command in the same cycle.
    pub fn cycle(&mut self, inputs: CycleInputs) -> CycleOutcome {
        self.cycle = self.cycle.next();
        let now = self.cycle;

        // 1. Build the safety snapshot at THIS cycle, then the full proof bundle.
        let snapshot = SafetySnapshot {
            cycle: now,
            state: inputs.safety.state,
            hardware_estop_wired: inputs.safety.hardware_estop_wired,
            vacuum_interlock_ok: inputs.safety.vacuum_interlock_ok,
            all_limit_switches_ok: inputs.safety.all_limit_switches_ok,
            rotation_feedback_confirmed: inputs.safety.rotation_feedback_confirmed,
        };
        let safety_proof =
            SafetyProof { snapshot, acknowledged_residuals: self.acknowledged_residuals.clone() };
        let bundle = ProofBundle {
            link: inputs.link,
            motion: inputs.motion,
            perception: inputs.perception,
            configuration: inputs.configuration,
            timing: inputs.timing,
            safety: Proof::Present(safety_proof),
            evidence: inputs.evidence,
        };

        // 2. Evaluate the runtime contract.
        let contract = evaluate(&bundle, &self.config.limits);

        // 3. Feed faults: subsystem-reported, then contract-derived.
        for rf in &inputs.reported_faults {
            let event = FaultEvent { code: rf.code, subject: rf.subject, cycle: now };
            if rf.present {
                self.fault_engine.observe_active(event);
            } else {
                self.fault_engine.observe_cleared(rf.code, rf.subject, now);
            }
        }
        for event in faults_from_contract(contract, now) {
            self.fault_engine.observe_active(event);
        }
        self.fault_engine.end_of_cycle(now);

        // 4. Arbitrate and quarantine.
        let fault_decision = self.fault_engine.decide();
        self.update_quarantines(&fault_decision, now);

        // 5. A stopping response drives the machine to Faulted, before any command.
        let mut stop_issued = false;
        if matches!(
            fault_decision.response,
            FaultResponse::ControlledStop | FaultResponse::ImmediateStop
        ) && self.machine_state.motion_permitted()
        {
            self.machine_state = MachineState::Faulted;
            stop_issued = true;
        }

        // 6. Now the operator command.
        let is_operator_stop = matches!(inputs.command, OperatorCommand::Stop);
        let command =
            self.handle_command(inputs.command, contract, snapshot, now, inputs.wall_clock);
        if is_operator_stop {
            stop_issued = true;
        }

        CycleOutcome {
            cycle: now,
            machine_state: self.machine_state,
            contract,
            fault_decision: self.fault_engine.decide(),
            quarantined: self.quarantines_isolation(),
            command,
            stop_issued,
        }
    }

    fn handle_command(
        &mut self,
        command: OperatorCommand,
        contract: RuntimeContractState,
        snapshot: SafetySnapshot,
        now: CycleStamp,
        wall_clock: WallClock,
    ) -> CommandOutcome {
        match command {
            OperatorCommand::None => CommandOutcome::Idle,

            OperatorCommand::AcknowledgeResiduals { operator_id, residuals } => {
                self.acknowledged_residuals = residuals.clone();
                self.last_acknowledgement = Some(ResidualAcknowledgement {
                    operator_id,
                    at: wall_clock,
                    acknowledged: residuals,
                });
                CommandOutcome::Accepted { what: "residuals acknowledged" }
            }

            OperatorCommand::Arm => self.guarded_transition(
                MachineState::SafeIdle,
                MachineState::Armed,
                contract,
                snapshot,
                now,
                "arm",
            ),
            OperatorCommand::StartProduction => self.guarded_transition(
                MachineState::Armed,
                MachineState::Production,
                contract,
                snapshot,
                now,
                "start production",
            ),
            OperatorCommand::PauseToArmed => self.guarded_transition(
                MachineState::Production,
                MachineState::Armed,
                contract,
                snapshot,
                now,
                "pause to armed",
            ),

            OperatorCommand::Stop => {
                // A stop is never refused. Raise the operator-stop fault and go Faulted.
                self.fault_engine
                    .observe_active(FaultEvent::machine(FaultCode::OperatorStopRequest, now));
                if self.machine_state.motion_permitted()
                    || self.machine_state == MachineState::RtReady
                {
                    self.machine_state = MachineState::Faulted;
                }
                CommandOutcome::Accepted { what: "operator stop" }
            }

            OperatorCommand::ConfirmReHomed => {
                self.axes_rehomed = true;
                CommandOutcome::Accepted { what: "re-home confirmed" }
            }

            OperatorCommand::RequestReset(request) => {
                let outcome = self.fault_engine.apply_reset(
                    &request,
                    now,
                    self.machine_state,
                    snapshot.state,
                );
                match outcome {
                    ResetOutcome::Accepted { .. } => {
                        self.reset_accepted = true;
                        CommandOutcome::Accepted { what: "reset accepted" }
                    }
                    ResetOutcome::Refused { .. } => {
                        CommandOutcome::Refused { reason: RefusalReason::ResetRefused }
                    }
                }
            }

            OperatorCommand::ReturnToSafeIdle => {
                let out = self.guarded_transition(
                    MachineState::Faulted,
                    MachineState::SafeIdle,
                    contract,
                    snapshot,
                    now,
                    "return to safe idle",
                );
                // Leaving Faulted consumes the reset/re-home authority.
                if matches!(out, CommandOutcome::Accepted { .. }) {
                    self.reset_accepted = false;
                    self.axes_rehomed = false;
                }
                out
            }
        }
    }

    fn guarded_transition(
        &mut self,
        from: MachineState,
        to: MachineState,
        contract: RuntimeContractState,
        snapshot: SafetySnapshot,
        now: CycleStamp,
        what: &'static str,
    ) -> CommandOutcome {
        if self.machine_state != from {
            return CommandOutcome::Refused { reason: RefusalReason::WrongState { needed: what } };
        }
        let mut ctx = self.transition_context(contract, snapshot);
        ctx.cycle = now;
        match transition(from, to, &ctx) {
            Ok(next) => {
                self.machine_state = next;
                CommandOutcome::Accepted { what }
            }
            Err(TransitionError::GuardFailed { reason }) => CommandOutcome::Refused {
                reason: RefusalReason::GuardRefused { detail: describe_guard(reason) },
            },
            Err(TransitionError::IllegalTransition { .. }) => {
                CommandOutcome::Refused { reason: RefusalReason::WrongState { needed: what } }
            }
        }
    }

    fn transition_context(
        &self,
        contract: RuntimeContractState,
        snapshot: SafetySnapshot,
    ) -> TransitionContext {
        TransitionContext {
            cycle: snapshot.cycle,
            runtime_contract: contract,
            safety: snapshot,
            acknowledged_residuals: self.acknowledged_residuals.clone(),
            reset_accepted: self.reset_accepted,
            axes_rehomed: self.axes_rehomed,
        }
    }

    /// A snapshot for startup transitions, which do not depend on live safety inputs.
    fn startup_snapshot(&self) -> SafetySnapshot {
        SafetySnapshot::as_built(self.cycle)
    }

    /// Turn the fault decision's isolation scopes into quarantines with recovery
    /// conditions. A9: recovery is prohibited until stated conditions are met.
    fn update_quarantines(&mut self, decision: &FaultDecision, now: CycleStamp) {
        for scope in &decision.isolation {
            if matches!(scope, Isolation::None) {
                continue;
            }
            // Find the cause: the first active fault whose policy isolates this scope.
            let cause = decision
                .active_faults
                .iter()
                .find_map(|(code, subject)| {
                    self.config
                        .policies
                        .iter()
                        .find(|p| p.code == *code)
                        .filter(|p| p.isolation.resolve(*subject) == *scope)
                        .map(|_| *code)
                })
                .unwrap_or(FaultCode::OperatorStopRequest);
            let recovery: BTreeSet<RecoveryCondition> = [
                RecoveryCondition::CausingFaultCleared,
                RecoveryCondition::AuthorizedResetAccepted,
                RecoveryCondition::AxesReHomed,
            ]
            .into_iter()
            .collect();
            if let Ok(q) = Quarantine::new(*scope, cause, now, recovery) {
                self.quarantines.insert(q);
            }
        }
    }

    fn quarantines_isolation(&self) -> BTreeSet<Isolation> {
        self.quarantines.active().iter().map(|q| q.scope).collect()
    }

    /// The active quarantine set (for the constraint engine).
    #[must_use]
    pub fn quarantines(&self) -> &QuarantineSet {
        &self.quarantines
    }
}

fn describe_guard(reason: GuardFailure) -> &'static str {
    match reason {
        GuardFailure::RuntimeContractNotValid => "runtime contract is not Valid this cycle",
        GuardFailure::SafetyRefusedArming => "safety refused arming",
        GuardFailure::ResidualsUnacknowledged { .. } => "safety residuals not acknowledged",
        GuardFailure::ResetNotAccepted => "no accepted reset",
        GuardFailure::AxesNotReHomed => "axes not re-homed",
        GuardFailure::StaleSafetySnapshot => "stale safety snapshot",
    }
}
