//! The production gates: everything that must be true before the machine may move.
//!
//! A gate is a *fact about readiness*, evaluated from typed inputs and rendered with a
//! reason either way. Gates never fix anything — they refuse, and they say why. Several
//! of them stand in for hardware safety functions this machine does not have, and those
//! are flagged so the report cannot make a software check look like a hardware one.
//!
//! # ⚠ What these gates do NOT check, and the vendor does
//!
//! Every gate here is a fact about the **plan and the data**: limits authoritative, cycle
//! parameters consistent, profile blockers, plan ready, feeders calibrated, residuals
//! acknowledged, transport configured. None is a fact about the **machine's state right now**.
//!
//! The vendor's own run handler checks eleven of those before it will start a placement
//! run (`docs/udp-protocol.md` §10.25):
//!
//! | it refuses when | |
//! |---|---|
//! | the automatic cycle is already running | the machine is paused |
//! | the machine has not been reset | a limit alarm is active |
//! | the lower board's link is down | the upper board's link is down |
//! | nobody is logged in | any of the twelve Z axes is off origin |
//! | the machine is mid-reset | the head is mid-reset |
//!
//! and it checks `请先复位机器！` — "reset the machine first" — **twice**, once at the top
//! and once after the Z-origin loop. Their software treats reset as a hard precondition for
//! placement, not a convenience.
//!
//! ⚠ This gap is **named and not filled**. Adding `GateInputs` fields that no pipeline
//! populates would make the report state checks it does not perform — precisely the failure
//! these gates exist to prevent. Closing it means giving the pipeline a live machine-state
//! source first; the gates come after that, not before.

use smt_contract::feeder_bank::FeederRefusal;
use smt_contract::safety_state::{ResidualAcknowledgement, SafetyResidual, SafetySnapshot};
use smt_contract::time::CycleStamp;

use crate::report::GateVerdict;

/// The typed facts the gates are evaluated from. Each is produced by the pipeline from
/// real data; none is a default.
#[derive(Debug, Clone, Default)]
pub struct GateInputs {
    /// Whether the motion limits in force are asserted validated (not the placeholder).
    pub limits_authoritative: bool,
    /// Whether the cycle parameters are internally consistent (`CycleParams::problems`).
    pub cycle_params_consistent: bool,
    /// Result of the migration → freeze readiness check: `None` if this subcommand did
    /// not evaluate it, `Some(0)` if a profile can be frozen, `Some(n)` for n blockers.
    /// Tri-state on purpose: "not evaluated" must never be rendered as "0 blockers".
    pub profile_blockers: Option<usize>,
    /// Whether the plan is fit to drive the machine (`Plan::is_production_ready`).
    pub plan_ready: Option<bool>,
    /// The operator's acknowledgement of the standing safety residuals, if any.
    pub acknowledgement: Option<ResidualAcknowledgement>,
    /// Whether a real transport is configured (a non-empty serial port).
    pub transport_configured: bool,
    /// The feeder gate's refusals, when the bank was evaluated for this run:
    /// `None` if no calibration store was configured (not evaluated — never
    /// rendered as "all calibrated"), `Some(vec![])` when every slot the job
    /// needs admits, `Some(refusals)` naming the slots that must be
    /// (re-)taught first. Tri-state on purpose, like `profile_blockers`.
    pub feeder_refusals: Option<Vec<FeederRefusal>>,
}

/// The safety residuals **active** on the machine as built, taken from the contract's
/// own snapshot rather than a constant.
///
/// This matters: `SafetyResidual::AS_BUILT` lists the three wiring facts, but the
/// snapshot adds `UnverifiedRotationFeedback` while the R-axis feedback question is
/// open — so four are active today. An acknowledgement that covers only the constant is
/// rejected by the supervisor, and this app must judge acknowledgements by the same set
/// the supervisor does, or its own gate would pass what the supervisor refuses. The
/// cycle stamp does not influence which residuals are active.
#[must_use]
pub fn active_residuals() -> Vec<SafetyResidual> {
    SafetySnapshot::as_built(CycleStamp(0)).residuals()
}

/// The active safety residuals, rendered for the report. Never empty on this machine.
#[must_use]
pub fn residual_lines() -> Vec<String> {
    active_residuals().iter().map(|r| r.describe().to_owned()).collect()
}

/// Evaluate every gate. The order is the order an operator should fix them in.
#[must_use]
pub fn evaluate(inputs: &GateInputs) -> Vec<GateVerdict> {
    let mut gates = Vec::new();

    // ⚠ Stands in for a hardware safety function: with no E-stop, the operator's
    // informed acknowledgement is the only thing between them and the gantry.
    let active = active_residuals();
    let (passed, detail) = match &inputs.acknowledgement {
        Some(ack) if ack.covers(&active) => (
            true,
            format!("acknowledged by {} ({} residuals)", ack.operator_id, ack.acknowledged.len()),
        ),
        Some(ack) => (
            false,
            format!("acknowledgement by {} does not cover every active residual", ack.operator_id),
        ),
        None => (
            false,
            // ⚠ Names what is actually residual on this machine. The E-stop was
            // confirmed working on 2026-09-07 (`docs/SAFETY-RESIDUALS.md`), so the old
            // wording — "the only stop available is a software one" — became false, and
            // a false safety message trains the operator to dismiss the real ones.
            "no operator has acknowledged the standing residuals: the only stop that \
             does not run through this software needs a person to press it, and the \
             wiring is single-channel, unmonitored and unguarded"
                .to_owned(),
        ),
    };
    gates.push(GateVerdict {
        gate: "residuals_acknowledged".into(),
        passed,
        detail,
        safety_relevant: true,
    });

    // ⚠ Placeholder limits are deliberately slow, but they are still not the machine's.
    gates.push(GateVerdict {
        gate: "limits_authoritative".into(),
        passed: inputs.limits_authoritative,
        detail: if inputs.limits_authoritative {
            "motion limits asserted validated on the machine".into()
        } else {
            "motion limits are the non-authoritative placeholder; measure and validate them".into()
        },
        safety_relevant: true,
    });

    gates.push(GateVerdict {
        gate: "cycle_params_consistent".into(),
        passed: inputs.cycle_params_consistent,
        detail: if inputs.cycle_params_consistent {
            "safe height clears the work; purge pulse within the qualified window".into()
        } else {
            "cycle parameters are inconsistent (safe height or purge window)".into()
        },
        safety_relevant: true,
    });

    let (passed, detail) = match inputs.profile_blockers {
        Some(0) => (true, "a production profile can be frozen from the migrated data".to_owned()),
        Some(n) => {
            (false, format!("profile NOT READY: {n} blocker(s) — see the readiness section"))
        }
        None => (
            false,
            "profile readiness not evaluated by this subcommand (use `readiness` or `run`)"
                .to_owned(),
        ),
    };
    gates.push(GateVerdict {
        gate: "profile_frozen".into(),
        passed,
        detail,
        safety_relevant: false,
    });

    let (passed, detail) = match inputs.plan_ready {
        Some(true) => (true, "plan has no defects".to_owned()),
        Some(false) => (false, "plan carries defects — see the plan section".to_owned()),
        None => (false, "no plan was built".to_owned()),
    };
    gates.push(GateVerdict {
        gate: "plan_production_ready".into(),
        passed,
        detail,
        safety_relevant: false,
    });

    // Safety-relevant: an uncalibrated feeder is a nozzle driven at a
    // guessed depth into a tape that may not be where the table says it is.
    // The gate refuses the run and names every slot that needs teaching.
    let (passed, detail) = match &inputs.feeder_refusals {
        Some(refusals) if refusals.is_empty() => {
            (true, "every feeder the job needs is calibrated (pick point + depth)".to_owned())
        }
        Some(refusals) => (
            false,
            format!(
                "feeders NOT CALIBRATED: {} slot(s) refuse — {}",
                refusals.len(),
                refusals.iter().map(|r| r.describe()).collect::<Vec<_>>().join("; ")
            ),
        ),
        None => (
            false,
            "feeder calibration not evaluated: no calibration store configured, or the \
             configured store could not be read (see the run log) — a run never arms \
             on a calibration state it did not read"
                .to_owned(),
        ),
    };
    gates.push(GateVerdict {
        gate: "feeders_calibrated".into(),
        passed,
        detail,
        safety_relevant: true,
    });

    gates.push(GateVerdict {
        gate: "transport_configured".into(),
        passed: inputs.transport_configured,
        // ⚠ The wording used to say "no serial port configured", which is misleading on
        // this machine: there is no serial link at all. The live link is UDP to TWO
        // controllers (`smt_link::udp`), and the config's `[serial]` section is a
        // leftover of the superseded RS-232 reading — closing that is its own change.
        detail: if inputs.transport_configured {
            "a transport is configured in [serial]".into()
        } else {
            "no transport configured; only a loopback dry run is possible. \
             ⚠ Note this machine's real link is UDP to two controllers, not serial — \
             see docs/udp-protocol.md §1"
                .into()
        },
        safety_relevant: false,
    });

    gates
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::time::WallClock;

    #[test]
    fn as_built_machine_fails_every_gate_with_a_reason() {
        let gates = evaluate(&GateInputs::default());
        assert!(!gates.is_empty());
        assert!(gates.iter().all(|g| !g.passed), "nothing is ready as built");
        assert!(gates.iter().all(|g| !g.detail.is_empty()), "every refusal says why");
        assert!(
            gates.iter().any(|g| g.gate == "residuals_acknowledged" && g.safety_relevant),
            "the acknowledgement gate is safety-relevant"
        );
    }

    #[test]
    fn a_partial_acknowledgement_does_not_pass() {
        let ack = ResidualAcknowledgement {
            operator_id: "op".into(),
            at: WallClock::from_unix_millis(0),
            acknowledged: vec![SafetyResidual::NoGuardInterlock],
        };
        let gates = evaluate(&GateInputs { acknowledgement: Some(ack), ..Default::default() });
        let g = gates.iter().find(|g| g.gate == "residuals_acknowledged").unwrap();
        assert!(!g.passed, "one of several residuals is not an acknowledgement");
    }

    #[test]
    fn acknowledging_only_the_as_built_constant_is_not_enough() {
        // AS_BUILT has four entries; the snapshot adds UnverifiedRotationFeedback, so an
        // acknowledgement of the constant alone must be refused — as the supervisor
        // refuses it. This is the bug the dry run caught.
        let ack = ResidualAcknowledgement {
            operator_id: "op".into(),
            at: WallClock::from_unix_millis(0),
            acknowledged: SafetyResidual::AS_BUILT.to_vec(),
        };
        let gates = evaluate(&GateInputs { acknowledgement: Some(ack), ..Default::default() });
        assert!(!gates.iter().find(|g| g.gate == "residuals_acknowledged").unwrap().passed);
        assert!(active_residuals().contains(&SafetyResidual::UnverifiedRotationFeedback));
    }

    #[test]
    fn a_full_acknowledgement_passes_that_gate_only() {
        let ack = ResidualAcknowledgement {
            operator_id: "op".into(),
            at: WallClock::from_unix_millis(0),
            acknowledged: active_residuals(),
        };
        let gates = evaluate(&GateInputs { acknowledgement: Some(ack), ..Default::default() });
        assert!(gates.iter().find(|g| g.gate == "residuals_acknowledged").unwrap().passed);
        assert!(!gates.iter().find(|g| g.gate == "limits_authoritative").unwrap().passed);
    }

    #[test]
    fn residual_lines_cover_every_active_residual() {
        let lines = residual_lines();
        assert_eq!(lines.len(), active_residuals().len());
        assert!(
            lines.len() > SafetyResidual::AS_BUILT.len(),
            "the active set exceeds the constant"
        );
        assert!(lines.iter().any(|l| l.contains("Single-channel safety wiring")));
    }

    #[test]
    fn feeders_calibrated_gate_is_tri_state() {
        use smt_contract::pneumatic::HeadId;

        // Not evaluated (no store configured) refuses — never "all calibrated".
        let gates = evaluate(&GateInputs::default());
        let g = gates.iter().find(|g| g.gate == "feeders_calibrated").unwrap();
        assert!(!g.passed);
        assert!(g.safety_relevant, "an uncalibrated feeder is a safety refusal");
        assert!(g.detail.contains("not evaluated"), "{}", g.detail);

        // Refusals name the slots.
        let gates = evaluate(&GateInputs {
            feeder_refusals: Some(vec![
                FeederRefusal::NotCalibrated(16),
                FeederRefusal::PickDepthNotReady { slot: 18, head: HeadId(4) },
            ]),
            ..Default::default()
        });
        let g = gates.iter().find(|g| g.gate == "feeders_calibrated").unwrap();
        assert!(!g.passed);
        assert!(g.detail.contains("16"), "{}", g.detail);
        assert!(g.detail.contains("18"), "{}", g.detail);

        // An empty refusal list passes.
        let gates = evaluate(&GateInputs { feeder_refusals: Some(vec![]), ..Default::default() });
        assert!(gates.iter().find(|g| g.gate == "feeders_calibrated").unwrap().passed);
    }
}
