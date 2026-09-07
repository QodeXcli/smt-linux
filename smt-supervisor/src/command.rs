//! Operator commands, and the authority rules around them (Axiom A1).
//!
//! Every way an operator can influence the machine enters through here and is evaluated
//! by the [`crate::Supervisor`] against the current safety and contract state. The UI
//! constructs an [`OperatorCommand`]; it never calls `machine_state::transition` itself.
//! That is Axiom A1 — no authority inversion — made structural: the supervisor is the
//! single choke point, so the UI *cannot* command a transition the guards would refuse.

use smt_contract::fault::ResetRequest;
use smt_contract::safety_state::SafetyResidual;

/// A command from the operator UI for one supervisory cycle.
///
/// At most one command is acted on per cycle; the supervisor evaluates it against the
/// guards and may refuse it. A refusal is data (see [`crate::CommandOutcome`]), never a
/// silent no-op.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OperatorCommand {
    /// No command this cycle.
    None,
    /// Acknowledge the standing safety residuals (single-channel wiring, no EDM, no
    /// guard interlock). Required before arming — production cannot start until a named
    /// operator has accepted that the only *automatic* stop is a software one.
    AcknowledgeResiduals {
        /// Who acknowledged.
        operator_id: String,
        /// Which residuals were shown and accepted.
        residuals: Vec<SafetyResidual>,
    },
    /// Move `SafeIdle -> Armed`. Refused unless the contract is Valid, safety permits
    /// arming, and the residuals are acknowledged.
    Arm,
    /// Move `Armed -> Production`. Refused unless the contract is still Valid this cycle.
    StartProduction,
    /// Move `Production -> Armed` (pause production without disarming).
    PauseToArmed,
    /// An operator-commanded stop. Always honoured: it raises
    /// [`smt_contract::fault::FaultCode::OperatorStopRequest`] and drives the machine to
    /// `Faulted`. A stop is never refused.
    Stop,
    /// Record that the axes have been re-homed after a stop that may have lost position.
    /// A prerequisite for leaving `Faulted`.
    ConfirmReHomed,
    /// Request a fault reset (Axiom A3). Clears latches whose conditions have cleared;
    /// does not by itself return the machine to production.
    RequestReset(ResetRequest),
    /// After an accepted reset and a re-home, move `Faulted -> SafeIdle`.
    ReturnToSafeIdle,
}

/// What happened to an operator command this cycle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandOutcome {
    /// No command was issued.
    Idle,
    /// The command was accepted and took effect.
    Accepted {
        /// A short description for the operator log.
        what: &'static str,
    },
    /// The command was refused, with a machine-readable reason.
    Refused {
        /// Why.
        reason: RefusalReason,
    },
}

/// Why a command was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RefusalReason {
    /// The command is not valid from the current machine state.
    WrongState {
        /// A short description of what state it needed.
        needed: &'static str,
    },
    /// A state-transition guard refused (contract not valid, safety refused, residuals
    /// unacknowledged, reset not accepted, axes not re-homed).
    GuardRefused {
        /// The guard failure, rendered for the log.
        detail: &'static str,
    },
    /// A reset was refused by the fault engine.
    ResetRefused,
}
