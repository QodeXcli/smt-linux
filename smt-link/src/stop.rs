//! One stop, three controllers, three links.
//!
//! # The gap this closes
//!
//! `CLAUDE.md`, on the 2026-09-26 split:
//!
//! > ⚠⚠ **A stop must now reach three independent controllers over three independent
//! > links, and only the E-stop reaches all three.** Any software stop that fails to fan
//! > out to all three leaves part of the machine running — and the part that keeps the
//! > *gantry* moving is now a different device from the part that keeps a *nozzle* down on
//! > a board. ⚠ `smt-contract`'s arm gate and `degraded.rs` admission check are
//! > **per-command, not per-link**; nothing models "a stop was accepted by two of three
//! > controllers". That is a gap to close in code.
//!
//! This module is that model. It is deliberately small, and the three properties that
//! matter are all enforced by its shape rather than by the caller remembering them:
//!
//! 1. **Every target is attempted.** [`fan_out`] does not stop at the first failure. A
//!    `?` on the first link would leave the other two running, which is the exact failure
//!    the note describes.
//! 2. **Partial acceptance is a first-class outcome.** [`StopFanout::is_complete`] is
//!    `false` when any target was not reached, and [`StopFanout::unreached`] names them —
//!    with [`StopTarget::still_moving`] saying, in plain words, which part of the machine
//!    that leaves running.
//! 3. **A failure is never read as "did not happen".** A command that failed on the way
//!    out may still have been executed; the host cannot tell. So
//!    [`StopDelivery::Failed`] means *unknown*, and nothing here converts it to "the
//!    machine is still moving" or to "the stop landed".
//!
//! # ⚠⚠ What this does not do
//!
//! It does not make an unattended run safe. Every path here is software, over three
//! networks, on a machine whose only automatic stop is a person's hand on the E-stop:
//! single-channel wiring, no external device monitoring, no guard interlock
//! (`docs/SAFETY-RESIDUALS.md`). The E-stop cuts the power path and reaches all three
//! controllers because it is not a message. This module sends messages.

use std::collections::BTreeMap;

/// One of the three controllers a stop has to reach.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum StopTarget {
    /// The vendor gantry board, `192.168.1.116:1000` — the **feeders (80), the conveyor
    /// and its clamp, the vacuum pump and the rail width**. It no longer moves the gantry.
    GantryBoard,
    /// The vendor head board, `192.168.2.116:2000` — the twelve Z lifts, the twelve
    /// rotations, the 24 valve outputs and the purge.
    HeadBoard,
    /// The `ZMC304X-1`, `192.168.0.11` — X, Y1 and Y2 since 2026-09-26.
    MotionController,
}

impl StopTarget {
    /// All three, in a stable order.
    pub const ALL: [StopTarget; 3] =
        [StopTarget::GantryBoard, StopTarget::HeadBoard, StopTarget::MotionController];

    /// The address this project uses for the target, for the operator log.
    #[must_use]
    pub const fn address(self) -> &'static str {
        match self {
            StopTarget::GantryBoard => "192.168.1.116:1000",
            StopTarget::HeadBoard => "192.168.2.116:2000",
            StopTarget::MotionController => "192.168.0.11",
        }
    }

    /// What is left running when this target is not reached.
    ///
    /// Written as the operator would need to read it at the machine, because that is when
    /// it will be read.
    #[must_use]
    pub const fn still_moving(self) -> &'static str {
        match self {
            StopTarget::GantryBoard => {
                "the feeders, the conveyor and its clamp, and the vacuum pump"
            }
            StopTarget::HeadBoard => {
                "the Z lifts, the rotations and the valves — a nozzle \
                                      may still be down on a board"
            }
            StopTarget::MotionController => "the gantry: X, Y1 and Y2",
        }
    }
}

/// What happened when a stop was sent to one target.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StopDelivery {
    /// The target accepted the stop.
    Accepted,
    /// The send failed.
    ///
    /// ⚠ This means **unknown**, not "did not stop": a datagram that failed on the way out
    /// may still have arrived, and a reply that was lost says nothing about the command.
    Failed {
        /// What the link reported.
        detail: String,
    },
    /// No attempt was made, with the reason.
    ///
    /// A target that is not configured in this installation is honest as
    /// `NotAttempted`; it is never silently counted as accepted.
    NotAttempted {
        /// Why.
        why: String,
    },
}

impl StopDelivery {
    /// Whether this delivery is known to have landed.
    #[must_use]
    pub const fn is_accepted(&self) -> bool {
        matches!(self, StopDelivery::Accepted)
    }
}

/// The fallback a lookup returns for a target that is not in the map at all. Never
/// `Accepted`: a stop nobody recorded is a stop nobody can show landed.
static NOT_IN_MAP: StopDelivery = StopDelivery::NotAttempted { why: String::new() };

/// The result of one stop across every target.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StopFanout {
    outcomes: BTreeMap<StopTarget, StopDelivery>,
}

impl StopFanout {
    /// Build a fan-out result from the per-target outcomes.
    ///
    /// A target absent from `outcomes` is recorded as [`StopDelivery::NotAttempted`]
    /// rather than omitted, so a report cannot read "two of two accepted" on a machine
    /// that has three controllers.
    #[must_use]
    pub fn new(outcomes: impl IntoIterator<Item = (StopTarget, StopDelivery)>) -> Self {
        let mut map: BTreeMap<_, _> = outcomes.into_iter().collect();
        for t in StopTarget::ALL {
            map.entry(t).or_insert_with(|| StopDelivery::NotAttempted {
                why: "no stop was sent to this controller".into(),
            });
        }
        Self { outcomes: map }
    }

    /// The outcome for one target.
    ///
    /// [`StopFanout::new`] fills every target in, so this is total; a map that somehow
    /// lost one is reported as not attempted rather than as accepted.
    #[must_use]
    pub fn delivery(&self, target: StopTarget) -> &StopDelivery {
        self.outcomes.get(&target).unwrap_or(&NOT_IN_MAP)
    }

    /// Whether every one of the three accepted the stop.
    #[must_use]
    pub fn is_complete(&self) -> bool {
        StopTarget::ALL.iter().all(|t| self.delivery(*t).is_accepted())
    }

    /// How many targets accepted — the "two of three" the note asks for.
    #[must_use]
    pub fn accepted_count(&self) -> usize {
        StopTarget::ALL.iter().filter(|t| self.delivery(**t).is_accepted()).count()
    }

    /// The targets that did not accept, in a stable order.
    #[must_use]
    pub fn unreached(&self) -> Vec<StopTarget> {
        StopTarget::ALL.iter().copied().filter(|t| !self.delivery(*t).is_accepted()).collect()
    }

    /// Lines for the operator, one per target that did not accept.
    ///
    /// Empty when the stop was complete. This is what an operator reads before deciding
    /// whether to hit the E-stop, so it names the machinery, not the protocol.
    #[must_use]
    pub fn operator_lines(&self) -> Vec<String> {
        self.unreached()
            .into_iter()
            .map(|t| {
                let detail = match self.delivery(t) {
                    StopDelivery::Accepted => "accepted".to_string(),
                    StopDelivery::Failed { detail } => {
                        format!("the send failed ({detail}); whether it arrived is unknown")
                    }
                    StopDelivery::NotAttempted { why } => format!("not attempted: {why}"),
                };
                format!(
                    "STOP NOT CONFIRMED on {:?} ({}): {detail}. Still possibly moving: {}. \
                     Use the E-stop.",
                    t,
                    t.address(),
                    t.still_moving()
                )
            })
            .collect()
    }
}

/// Send a stop to every target, attempting all three whatever any one of them does.
///
/// `send` is called once per target and returns the link's own result. It is **not**
/// short-circuited: a failure on the first link does not prevent the other two from being
/// asked, because the whole point of a fan-out is that the links are independent.
pub fn fan_out<F>(mut send: F) -> StopFanout
where
    F: FnMut(StopTarget) -> Result<(), String>,
{
    let outcomes = StopTarget::ALL.into_iter().map(|t| {
        let outcome = match send(t) {
            Ok(()) => StopDelivery::Accepted,
            Err(detail) => StopDelivery::Failed { detail },
        };
        (t, outcome)
    });
    StopFanout::new(outcomes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    #[test]
    fn a_complete_stop_is_complete_and_says_nothing_to_the_operator() {
        let f = fan_out(|_| Ok(()));
        assert!(f.is_complete());
        assert_eq!(f.accepted_count(), 3);
        assert!(f.unreached().is_empty());
        assert!(f.operator_lines().is_empty());
    }

    #[test]
    fn the_first_failure_does_not_prevent_the_other_two_from_being_asked() {
        // This is the property the whole module exists for: a `?` here would leave the
        // head board and the ZMC running.
        let asked = RefCell::new(Vec::new());
        let f = fan_out(|t| {
            asked.borrow_mut().push(t);
            if t == StopTarget::GantryBoard {
                Err("no route to host".into())
            } else {
                Ok(())
            }
        });
        assert_eq!(asked.borrow().len(), 3, "not every controller was asked");
        assert_eq!(f.accepted_count(), 2);
        assert!(!f.is_complete());
        assert_eq!(f.unreached(), vec![StopTarget::GantryBoard]);
    }

    #[test]
    fn two_of_three_is_representable_which_is_what_claude_md_asked_for() {
        let f = fan_out(|t| {
            if t == StopTarget::MotionController {
                Err("socket closed".into())
            } else {
                Ok(())
            }
        });
        assert_eq!(f.accepted_count(), 2);
        let lines = f.operator_lines();
        assert_eq!(lines.len(), 1);
        assert!(lines[0].contains("the gantry: X, Y1 and Y2"));
        assert!(lines[0].contains("E-stop"));
    }

    #[test]
    fn a_failed_send_is_unknown_and_never_counted_as_accepted() {
        let f = fan_out(|_| Err("timeout".into()));
        assert_eq!(f.accepted_count(), 0);
        for t in StopTarget::ALL {
            assert!(matches!(f.delivery(t), StopDelivery::Failed { .. }));
            assert!(!f.delivery(t).is_accepted());
        }
    }

    #[test]
    fn a_target_nobody_sent_to_is_not_attempted_rather_than_missing() {
        // A report over a partial map must not read "1 of 1 accepted".
        let f = StopFanout::new([(StopTarget::HeadBoard, StopDelivery::Accepted)]);
        assert_eq!(f.accepted_count(), 1);
        assert_eq!(f.unreached().len(), 2);
        assert!(matches!(
            f.delivery(StopTarget::MotionController),
            StopDelivery::NotAttempted { .. }
        ));
    }

    #[test]
    fn every_target_names_the_machinery_it_leaves_running() {
        for t in StopTarget::ALL {
            assert!(!t.still_moving().is_empty());
            assert!(!t.address().is_empty());
        }
        // The distinction the note draws: the gantry and a nozzle are now different devices.
        assert_ne!(
            StopTarget::MotionController.still_moving(),
            StopTarget::HeadBoard.still_moving()
        );
    }
}
