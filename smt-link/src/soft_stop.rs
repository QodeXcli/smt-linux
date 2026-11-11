//! The console's soft stop, run against the head backend the file names (head-backend
//! step S15).
//!
//! [`crate::udp::encode_soft_stop_all`] lists what the console sends when its STOP is
//! pressed: `101n`, `102n` and `106r` to the gantry board, then `106r` to the head board.
//! That list is the vendor's, and it is not edited. This module is what *runs* it, and it
//! differs from a bare loop in exactly one way: when `head-backend.json` says a PLC
//! backend, the head step is **not sent** (the vendor head board is not the head any
//! more, and a datagram to its old address would be a stop to a board that is not there)
//! and the line the operator reads says so, instead of saying that both boards were
//! stopped.
//!
//! # What does not change
//!
//! With no file, or a file that says `vendor-udp`, the steps go out in the order they are
//! listed and the two lines are word for word the lines the console showed before this
//! step. Every step is attempted even when an earlier one fails, as the console's rule is.
//! The backend file is read only when the first head step is reached, so the three gantry
//! frames never wait on a file.
//!
//! # ⚠ What this does not do
//!
//! * It does **not** stop the head PLC. This console has no PLC stop leg; that is the
//!   server's (`SmtHeadPlc.V1.HeadPlcStopLeg`), and whether the console should have one is
//!   decision 16, which is not decided. Under a PLC backend a click on the console's STOP
//!   stops nothing on the head, and the line says so.
//! * A file that was opened and that the console cannot understand leaves the head step
//!   **sent**. That is the opposite fail direction from the lamp's
//!   (`camera_service.py`), on purpose: an extra `106r` to an address that is not the head
//!   is harmless, and a stop dropped on a machine that still has the vendor head board is
//!   not. The line says that the file could not be understood. A read that does not come
//!   back within [`crate::head_backend::READ_DEADLINE`] is `NoAnswer` and sends the head
//!   frame in the same way (combined review, item r1-27), but its line does not say that a
//!   file is present: no file was seen, so it says that the head backend file could not be
//!   read in time and names the places looked in (regression review, rank 9). A path that
//!   could not be opened (`NotOpened`: a name below a regular file, a symbolic link loop, a
//!   share that is down) sends the head frame in the same way and its line, too, does not
//!   say that a file is present: it names the path and says that it could not be opened,
//!   with the operating system's error (re-review of the second fix chain, item 6). Whether
//!   that direction is the right one is the owner's (open item 3 of the S15 entry).
//! * **The lines and the legs follow what happened, not what the file was.** (Combined
//!   review, item r1-45.) The direction above is one line of
//!   `HeadBackendReading::head_is_not_the_vendor_board` in `head_backend.rs`, not a line
//!   of this module: the "sent" in the Unreadable note, the vendor lines and the legs are
//!   all chosen from the head step's outcome (left this PC, failed, refused). If the
//!   direction is ever flipped the head step is refused and the line says so; it does not
//!   go on saying that the head half was sent. The private `run_soft_stop_with` takes the
//!   refusal rule as a parameter so a test can run that direction.
//! * Every frame is "sent", never "acknowledged": the vendor boards acknowledge nothing.
//!   The effect of `106r` on a Z lift is unproven, and `106r` is inferred from the vendor's
//!   limit handler, not captured.
//! * The E-stop is single-channel, has no external device monitoring and no guard
//!   interlock, and needs a person. It is still the only stop known to reach all three
//!   controllers. Nothing here is a safety function.

use crate::head_backend::HeadBackendReading;
use crate::udp::ControllerId;
use crate::udp::SequenceStep;
use smt_contract::stop_legs::{HeadKind, LegOutcome, StopLeg, StopLegId, StopLegs};
use std::fmt::Display;
use std::path::PathBuf;

/// What a soft stop did, and the line to show.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SoftStopReport {
    /// The payloads that left this host, in the order they were sent.
    pub sent: Vec<String>,
    /// The steps that were attempted and failed, each as `"<payload> to <board>: <error>"`.
    pub failed: Vec<String>,
    /// The payloads that were not sent because the backend file says a PLC backend.
    pub refused: Vec<String>,
    /// The three legs of the stop (the motion controller is always `NotSent`: the console
    /// has no link to it).
    pub legs: StopLegs,
    /// The line for the operator.
    pub text: String,
}

impl SoftStopReport {
    /// Did every step of the stop leave this host? ⚠ This says nothing about whether any
    /// controller acted on it, and it is `false` for a refused head step.
    #[must_use]
    pub fn every_step_sent(&self) -> bool {
        self.failed.is_empty() && self.refused.is_empty()
    }
}

/// Count of frames for one board in a stop.
#[derive(Default)]
struct Tally {
    attempted: usize,
    left: usize,
    refused: usize,
}

/// Run the steps of a soft stop.
///
/// `read_backend` is called at most once, when the first head step is reached. `send`
/// sends one datagram and is given the board and the bytes.
///
/// A step to the head is skipped only when the reading says the head is not the vendor
/// board ([`HeadBackendReading::head_is_not_the_vendor_board`]); every other step is
/// attempted whatever happened before it.
pub fn run_soft_stop<E: Display>(
    steps: &[SequenceStep],
    read_backend: impl FnOnce() -> HeadBackendReading,
    send: impl FnMut(ControllerId, &[u8]) -> Result<(), E>,
) -> SoftStopReport {
    run_soft_stop_with(steps, read_backend, send, HeadBackendReading::head_is_not_the_vendor_board)
}

/// [`run_soft_stop`] with the rule that refuses the head step as a parameter. The public
/// function fills it with the rule that is in force; only the tests give another, to run
/// the direction that no public call can reach.
fn run_soft_stop_with<E: Display>(
    steps: &[SequenceStep],
    read_backend: impl FnOnce() -> HeadBackendReading,
    mut send: impl FnMut(ControllerId, &[u8]) -> Result<(), E>,
    refuses_head: impl Fn(&HeadBackendReading) -> bool,
) -> SoftStopReport {
    let mut read_backend = Some(read_backend);
    let mut backend: Option<HeadBackendReading> = None;
    let mut sent: Vec<String> = Vec::new();
    let mut failed: Vec<String> = Vec::new();
    let mut refused: Vec<String> = Vec::new();
    let mut gantry = Tally::default();
    let mut head = Tally::default();

    for step in steps {
        let tally = match step.controller {
            ControllerId::Gantry => &mut gantry,
            ControllerId::Head => &mut head,
        };
        tally.attempted += 1;
        if step.controller == ControllerId::Head {
            if backend.is_none() {
                backend = read_backend.take().map(|read| read());
            }
            if backend.as_ref().is_some_and(&refuses_head) {
                tally.refused += 1;
                refused.push(step.payload.clone());
                continue;
            }
        }
        match send(step.controller, step.payload.as_bytes()) {
            Ok(()) => {
                tally.left += 1;
                sent.push(step.payload.clone());
            }
            Err(e) => failed.push(format!("{} to {:?}: {e}", step.payload, step.controller)),
        }
    }

    let backend = backend.unwrap_or(HeadBackendReading::NoFile);
    let legs = build_legs(&gantry, &head, &backend);
    let text = build_text(&sent, &failed, &refused, &backend, &legs, &head);
    SoftStopReport { sent, failed, refused, legs, text }
}

fn build_legs(gantry: &Tally, head: &Tally, backend: &HeadBackendReading) -> StopLegs {
    let motion = StopLeg::new(
        LegOutcome::NotSent,
        "this console has no link to the motion controller (the ZMC); nothing was sent to it",
    );
    let gantry_leg = sent_leg("gantry board", gantry);
    // The head leg follows the head step's outcome (refused, or sent/failed), not the
    // reading's variant (combined review, item r1-45).
    let head_leg = if head.refused > 0 {
        StopLeg::new(
            LegOutcome::NotSent,
            match backend {
                HeadBackendReading::Plc { file, backend } => format!(
                    "{} says {backend}: the vendor head board's frame was not sent, and this \
                     console has no stop for the head PLC (pending decision 16); nothing was \
                     sent to the head",
                    file.display()
                ),
                HeadBackendReading::Unreadable { file, why } => format!(
                    "{} is present but this console cannot tell what it says ({why}): the \
                     vendor head board's frame was not sent; nothing was sent to the head",
                    file.display()
                ),
                HeadBackendReading::NotOpened { file, why } => format!(
                    "{}: the vendor head board's frame was not sent; nothing was sent to the \
                     head",
                    not_opened_text(file, why)
                ),
                HeadBackendReading::NoAnswer { places, why } => format!(
                    "{}: the vendor head board's frame was not sent; nothing was sent to the \
                     head",
                    no_answer_text(places, why)
                ),
                HeadBackendReading::NoFile | HeadBackendReading::VendorUdp { .. } => {
                    "the head frame was not sent".to_owned()
                }
            },
        )
    } else {
        sent_leg("head board", head)
    };
    // What the head leg talks to: the PLC only on a positive PLC reading. The vendor head
    // board acknowledges nothing, and every other reading is built as the vendor board.
    let kind = match backend {
        HeadBackendReading::Plc { .. } => HeadKind::Plc,
        HeadBackendReading::NoFile
        | HeadBackendReading::VendorUdp { .. }
        | HeadBackendReading::Unreadable { .. }
        | HeadBackendReading::NotOpened { .. }
        | HeadBackendReading::NoAnswer { .. } => HeadKind::VendorBoard,
    };
    StopLegs::new(motion, gantry_leg, head_leg, kind)
        .unwrap_or_else(|_| StopLegs::none_sent("the legs of this stop could not be built", kind))
}

/// The leg of a board that really is the board: its frames either all left this PC or
/// the leg is `NotSent` (a partly sent leg is `NotSent` too, with the count in its reason;
/// the contract documents that the count of sent legs then understates). The boards
/// acknowledge nothing, so the best outcome is `SentNotConfirmed`.
fn sent_leg(board: &str, t: &Tally) -> StopLeg {
    if t.attempted == 0 {
        StopLeg::new(LegOutcome::NotSent, format!("no {board} frame was part of this stop"))
    } else if t.left == t.attempted {
        let which =
            if t.attempted == 1 { "the".to_owned() } else { format!("all {}", t.attempted) };
        let frames = if t.attempted == 1 { "frame" } else { "frames" };
        StopLeg::new(
            LegOutcome::SentNotConfirmed,
            format!("{which} {board} {frames} left this PC; the {board} acknowledges nothing"),
        )
    } else if t.attempted == 1 {
        StopLeg::new(LegOutcome::NotSent, format!("the {board} frame did not leave this PC"))
    } else {
        StopLeg::new(
            LegOutcome::NotSent,
            format!(
                "{} of {} {board} frames did not leave this PC",
                t.attempted - t.left,
                t.attempted
            ),
        )
    }
}

/// The places a read looked in, as a list a person can read. Empty is said, not hidden.
fn places_text(places: &[PathBuf]) -> String {
    if places.is_empty() {
        return "no place to look in was known".to_owned();
    }
    let paths: Vec<String> = places.iter().map(|p| p.display().to_string()).collect();
    format!("the places looked in: {}", paths.join(", "))
}

/// What a read that did not come back says about itself. It never says that a file is
/// present: nothing was seen (regression review, rank 9).
fn no_answer_text(places: &[PathBuf], why: &str) -> String {
    format!("the head backend file could not be read in time ({why}; {})", places_text(places))
}

/// What a path that could not be opened says about itself: it names the path and the
/// operating system's error, and it never says that a file is present, because nothing was
/// seen there (re-review of the second fix chain, item 6).
fn not_opened_text(file: &std::path::Path, why: &str) -> String {
    format!("the head backend file {} could not be opened ({why})", file.display())
}

/// What the head step did, for the NOTE of a reading the console could not use: said from
/// the tally, not from the reading (combined review, item r1-45).
fn head_clause(head: &Tally) -> String {
    if head.attempted == 0 {
        "no head frame was part of this stop.".to_owned()
    } else if head.left == head.attempted {
        "the head half was sent as under vendor-udp.".to_owned()
    } else {
        format!(
            "the head half was attempted as under vendor-udp, and {} of {} head \
             frames did not leave this PC (see FAILED above).",
            head.attempted - head.left,
            head.attempted
        )
    }
}

/// The line for the operator. It is chosen from what happened to the head step (refused,
/// sent, failed), not from the variant of the reading (combined review, item r1-45).
fn build_text(
    sent: &[String],
    failed: &[String],
    refused: &[String],
    backend: &HeadBackendReading,
    legs: &StopLegs,
    head: &Tally,
) -> String {
    // The vendor lines: word for word what the console showed before step S15.
    let vendor = if failed.is_empty() {
        format!(
            "STOP sent ({}). 106r goes to BOTH boards \u{2014} but it is inferred \
             from the vendor's limit handler, not captured. The E-stop is still the \
             only thing that cuts motor power whether or not a controller listens.",
            sent.join(" ")
        )
    } else {
        format!(
            "STOP PARTIAL \u{2014} sent ({}); FAILED ({}). USE THE E-STOP.",
            sent.join(" "),
            failed.join("; ")
        )
    };
    if !refused.is_empty() {
        // The head frame was not sent, whatever the reading was: the vendor line's claim
        // ("BOTH boards", or "the head half was sent") is false and must not appear.
        let sent_list = if sent.is_empty() { "none".to_owned() } else { sent.join(" ") };
        let failed_part = if failed.is_empty() {
            String::new()
        } else {
            format!("FAILED ({}). ", failed.join("; "))
        };
        let reason = match backend {
            HeadBackendReading::Plc { file, backend } => format!(
                "{} says {backend}, so the vendor head board's {} was refused, and this \
                 console has no stop for the head PLC (pending decision 16)",
                file.display(),
                refused.join(" ")
            ),
            HeadBackendReading::Unreadable { file, why } => format!(
                "{} is present but this console cannot tell what it says ({why}), and this \
                 console does not send the vendor head board's {} when it cannot tell",
                file.display(),
                refused.join(" ")
            ),
            HeadBackendReading::NotOpened { file, why } => format!(
                "{}, and this console does not send the vendor head board's {} when it \
                 cannot tell",
                not_opened_text(file, why),
                refused.join(" ")
            ),
            HeadBackendReading::NoAnswer { places, why } => format!(
                "{}, and this console does not send the vendor head board's {} when it \
                 cannot tell",
                no_answer_text(places, why),
                refused.join(" ")
            ),
            HeadBackendReading::NoFile | HeadBackendReading::VendorUdp { .. } => {
                format!("the vendor head board's {} was refused", refused.join(" "))
            }
        };
        return format!(
            "STOP PARTIAL \u{2014} THE HEAD WAS NOT STOPPED. Sent to the gantry board: \
             ({sent_list}). NOT SENT to the head: {reason}. {failed_part}Stop legs: {}. USE \
             THE E-STOP: it is single-channel, has no external device monitoring and no \
             guard interlock, needs a person, and is the only stop known to reach all three \
             controllers. 106r on the gantry board is inferred from the vendor's limit \
             handler, not captured, and its effect on a Z lift is unproven.",
            legs.summary()
        );
    }
    match backend {
        HeadBackendReading::Unreadable { file, why } => {
            // Say what the head step did, not what the reading would have it do.
            format!(
                "{vendor} NOTE: {} is present but this console cannot tell what it says \
                 ({why}), so {}",
                file.display(),
                head_clause(head)
            )
        }
        HeadBackendReading::NotOpened { file, why } => {
            // Nothing was seen at the path, so no file is said to be present (re-review of
            // the second fix chain, item 6).
            format!("{vendor} NOTE: {}, so {}", not_opened_text(file, why), head_clause(head))
        }
        HeadBackendReading::NoAnswer { places, why } => {
            // No file was seen, so no file is said to be present (regression review, rank 9).
            format!("{vendor} NOTE: {}, so {}", no_answer_text(places, why), head_clause(head))
        }
        HeadBackendReading::NoFile
        | HeadBackendReading::VendorUdp { .. }
        | HeadBackendReading::Plc { .. } => vendor,
    }
}

/// The legs as a JSON object, in the shape of the server's `stop_legs`:
/// `{"zmc":{"st":..,"why":..},"gantry":{..},"head":{..},"acknowledged":n,"sent":n,"total":3}`.
#[must_use]
pub fn stop_legs_json(legs: &StopLegs) -> String {
    let leg = |id: StopLegId| {
        let l = legs.leg(id);
        format!(
            r#""{}":{{"st":{},"why":{}}}"#,
            id.key(),
            json_string(l.outcome().st()),
            json_string(l.why())
        )
    };
    format!(
        r#"{{{},{},{},"acknowledged":{},"sent":{},"total":{}}}"#,
        leg(StopLegId::MotionController),
        leg(StopLegId::GantryBoard),
        leg(StopLegId::Head),
        legs.acknowledged(),
        legs.sent(),
        StopLegs::TOTAL
    )
}

fn json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if u32::from(c) < 0x20 => out.push_str(&format!("\\u{:04x}", u32::from(c))),
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::udp::encode_soft_stop_all;
    use std::cell::{Cell, RefCell};
    use std::path::PathBuf;

    const OLD_OK: &str = "STOP sent (101n 102n 106r 106r). 106r goes to BOTH boards \u{2014} but \
        it is inferred from the vendor's limit handler, not captured. The E-stop is still the \
        only thing that cuts motor power whether or not a controller listens.";

    fn plc(name: &str) -> HeadBackendReading {
        HeadBackendReading::Plc {
            file: PathBuf::from("head-backend.json"),
            backend: name.to_owned(),
        }
    }

    fn unreadable() -> HeadBackendReading {
        HeadBackendReading::Unreadable {
            file: PathBuf::from("head-backend.json"),
            why: "it is not valid JSON (test)".to_owned(),
        }
    }

    /// A path that could not be opened (re-review of the second fix chain, item 6).
    fn not_opened() -> HeadBackendReading {
        HeadBackendReading::NotOpened {
            file: PathBuf::from("/x/head-backend.json"),
            why: "Not a directory (os error 20)".to_owned(),
        }
    }

    /// A read that did not come back, with the two places the console looks in.
    fn no_answer() -> HeadBackendReading {
        HeadBackendReading::NoAnswer {
            places: vec![
                PathBuf::from("/start/head-backend.json"),
                PathBuf::from("/root/head-backend.json"),
            ],
            why: "reading it did not finish within 250 ms".to_owned(),
        }
    }

    /// Run the real step list against a recording sender. `fail` names payloads whose
    /// send fails.
    fn run(
        backend: HeadBackendReading,
        fail: &[&str],
    ) -> (SoftStopReport, Vec<(ControllerId, String)>) {
        let log: RefCell<Vec<(ControllerId, String)>> = RefCell::new(Vec::new());
        let report = run_soft_stop(
            &encode_soft_stop_all(),
            || backend,
            |c, bytes| {
                let p = String::from_utf8(bytes.to_vec()).unwrap();
                log.borrow_mut().push((c, p.clone()));
                if fail.contains(&p.as_str()) {
                    Err("boom")
                } else {
                    Ok(())
                }
            },
        );
        (report, log.into_inner())
    }

    /// As `run`, with the refusal rule flipped the way the owner might choose in open item 3
    /// of the S15 entry: a reading the console cannot use (an unreadable file, a path that
    /// could not be opened, or a read that did not come back) refuses the head step as well
    /// as a PLC reading. No public call can reach this; it is the private runner with
    /// another rule.
    fn run_flipped(
        backend: HeadBackendReading,
        fail: &[&str],
    ) -> (SoftStopReport, Vec<(ControllerId, String)>) {
        let log: RefCell<Vec<(ControllerId, String)>> = RefCell::new(Vec::new());
        let report = run_soft_stop_with(
            &encode_soft_stop_all(),
            || backend,
            |c, bytes| {
                let p = String::from_utf8(bytes.to_vec()).unwrap();
                log.borrow_mut().push((c, p.clone()));
                if fail.contains(&p.as_str()) {
                    Err("boom")
                } else {
                    Ok(())
                }
            },
            |r| {
                matches!(
                    r,
                    HeadBackendReading::Plc { .. }
                        | HeadBackendReading::Unreadable { .. }
                        | HeadBackendReading::NotOpened { .. }
                        | HeadBackendReading::NoAnswer { .. }
                )
            },
        );
        (report, log.into_inner())
    }

    fn all_four() -> Vec<(ControllerId, String)> {
        vec![
            (ControllerId::Gantry, "101n".to_owned()),
            (ControllerId::Gantry, "102n".to_owned()),
            (ControllerId::Gantry, "106r".to_owned()),
            (ControllerId::Head, "106r".to_owned()),
        ]
    }

    #[test]
    fn with_no_file_the_four_frames_go_out_in_order_and_the_line_is_the_old_line() {
        let (r, log) = run(HeadBackendReading::NoFile, &[]);
        assert_eq!(log, all_four());
        assert_eq!(r.text, OLD_OK);
        assert!(r.every_step_sent());
        assert!(r.refused.is_empty() && r.failed.is_empty());
        assert_eq!(r.sent, ["101n", "102n", "106r", "106r"]);
        // Regression review, rank 36: what the head leg talks to is the vendor board.
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    #[test]
    fn a_vendor_udp_file_is_the_same_as_no_file() {
        let (r, log) = run(HeadBackendReading::VendorUdp { file: PathBuf::from("hb.json") }, &[]);
        assert_eq!(log, all_four());
        assert_eq!(r.text, OLD_OK);
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    #[test]
    fn the_steps_are_the_ones_encode_soft_stop_all_lists() {
        // The runner adds no frame and drops none under vendor-udp.
        let want: Vec<(ControllerId, String)> =
            encode_soft_stop_all().into_iter().map(|s| (s.controller, s.payload)).collect();
        let (_, log) = run(HeadBackendReading::NoFile, &[]);
        assert_eq!(log, want);
    }

    #[test]
    fn a_plc_backend_sends_no_head_frame_and_keeps_the_gantry_frames_in_order() {
        for name in ["plc-sim", "plc-bench", "plc-t13", "plc-machine"] {
            let (r, log) = run(plc(name), &[]);
            assert_eq!(
                log,
                vec![
                    (ControllerId::Gantry, "101n".to_owned()),
                    (ControllerId::Gantry, "102n".to_owned()),
                    (ControllerId::Gantry, "106r".to_owned()),
                ],
                "{name}"
            );
            assert!(log.iter().all(|(c, _)| *c == ControllerId::Gantry), "{name}");
            assert_eq!(r.refused, ["106r"], "{name}");
            assert_eq!(r.sent, ["101n", "102n", "106r"], "{name}");
            assert!(!r.every_step_sent(), "{name}");
        }
    }

    #[test]
    fn a_plc_backend_says_that_the_head_was_not_stopped_and_keeps_the_residuals() {
        let (r, _) = run(plc("plc-sim"), &[]);
        for must in [
            "THE HEAD WAS NOT STOPPED",
            "plc-sim",
            "head-backend.json",
            "this console has no stop for the head PLC",
            "pending decision 16",
            "USE THE E-STOP",
            "single-channel",
            "no external device monitoring",
            "no guard interlock",
            "needs a person",
            "inferred from the vendor's limit handler, not captured",
            "unproven",
            "0 of 3 acknowledged, 1 of 3 sent",
        ] {
            assert!(r.text.contains(must), "missing {must:?} in {:?}", r.text);
        }
        // The vendor line's claim is false here and must not appear.
        assert!(!r.text.contains("BOTH boards"), "{}", r.text);
        assert!(!r.text.contains("STOP sent"), "{}", r.text);
    }

    #[test]
    fn under_a_plc_backend_the_head_leg_is_not_sent_and_the_gantry_leg_is_sent() {
        let (r, _) = run(plc("plc-bench"), &[]);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::NotSent);
        assert!(r.legs.leg(StopLegId::Head).why().contains("pending decision 16"));
        assert_eq!(r.legs.leg(StopLegId::GantryBoard).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.leg(StopLegId::MotionController).outcome(), LegOutcome::NotSent);
        assert_eq!(r.legs.acknowledged(), 0);
        assert_eq!(r.legs.sent(), 1);
        // Regression review, rank 36: only a positive PLC reading makes the head leg a PLC's.
        assert_eq!(r.legs.head_kind(), HeadKind::Plc);
    }

    #[test]
    fn under_vendor_udp_both_boards_are_sent_and_nothing_is_acknowledged() {
        let (r, _) = run(HeadBackendReading::NoFile, &[]);
        assert_eq!(r.legs.leg(StopLegId::GantryBoard).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.leg(StopLegId::MotionController).outcome(), LegOutcome::NotSent);
        assert_eq!(r.legs.acknowledged(), 0);
        assert_eq!(r.legs.sent(), 2);
    }

    #[test]
    fn a_file_the_console_cannot_understand_leaves_the_head_frame_sent_and_says_so() {
        let (r, log) = run(unreadable(), &[]);
        assert_eq!(log, all_four(), "a stop is not dropped on a file that cannot be read");
        assert!(r.refused.is_empty());
        assert!(r.text.starts_with(OLD_OK), "{}", r.text);
        assert!(r.text.contains("cannot tell what it says"), "{}", r.text);
        assert!(r.text.contains("not valid JSON (test)"), "{}", r.text);
        assert!(r.text.contains("sent as under vendor-udp"), "{}", r.text);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    #[test]
    fn an_unreadable_file_with_a_failed_head_send_does_not_say_the_head_half_was_sent() {
        // Combined review, item r1-45: "so the head half was sent" used to be appended
        // whatever the head send did. 106r fails for both boards here (the fake keys on the
        // payload), so the head leg is NotSent and the line must not say "was sent".
        let (r, log) = run(unreadable(), &["106r"]);
        assert_eq!(log, all_four(), "every step is attempted");
        assert_eq!(r.failed.len(), 2);
        assert!(!r.text.contains("was sent as under vendor-udp"), "{}", r.text);
        assert!(r.text.contains("cannot tell what it says"), "{}", r.text);
        assert!(r.text.contains("attempted as under vendor-udp"), "{}", r.text);
        assert!(r.text.contains("1 of 1 head frames did not leave this PC"), "{}", r.text);
        assert!(r.text.starts_with("STOP PARTIAL"), "{}", r.text);
        assert!(r.text.contains("USE THE E-STOP"), "{}", r.text);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::NotSent);
    }

    #[test]
    fn an_unreadable_file_with_a_good_head_send_still_says_it_was_sent() {
        // The line a person reads today in this case is kept word for word.
        let (r, _) = run(unreadable(), &[]);
        assert_eq!(
            r.text,
            format!(
                "{OLD_OK} NOTE: head-backend.json is present but this console cannot tell what \
                 it says (it is not valid JSON (test)), so the head half was sent as under \
                 vendor-udp."
            )
        );
    }

    #[test]
    fn if_the_direction_were_flipped_an_unreadable_file_refuses_the_head_frame_and_says_so() {
        // Combined review, item r1-45: the S15 entry said the direction was "a one-line
        // change in soft_stop.rs"; it is one line of head_backend.rs, and when it is
        // flipped the line and the legs must follow the refusal, not the reading.
        let (r, log) = run_flipped(unreadable(), &[]);
        assert_eq!(
            log,
            vec![
                (ControllerId::Gantry, "101n".to_owned()),
                (ControllerId::Gantry, "102n".to_owned()),
                (ControllerId::Gantry, "106r".to_owned()),
            ],
            "no head frame leaves"
        );
        assert_eq!(r.refused, ["106r"]);
        assert!(!r.every_step_sent());
        for must in [
            "THE HEAD WAS NOT STOPPED",
            "head-backend.json is present but this console cannot tell what it says",
            "not valid JSON (test)",
            "USE THE E-STOP",
            "single-channel",
            "no external device monitoring",
            "no guard interlock",
            "needs a person",
            "0 of 3 acknowledged, 1 of 3 sent",
        ] {
            assert!(r.text.contains(must), "missing {must:?} in {:?}", r.text);
        }
        for must_not in ["STOP sent", "BOTH boards", "was sent as under vendor-udp"] {
            assert!(!r.text.contains(must_not), "{must_not:?} in {:?}", r.text);
        }
        let head = r.legs.leg(StopLegId::Head);
        assert_eq!(head.outcome(), LegOutcome::NotSent);
        assert!(head.why().contains("cannot tell what it says"), "{}", head.why());
        assert!(head.why().contains("nothing was sent to the head"), "{}", head.why());
        assert_eq!(r.legs.sent(), 1);
    }

    #[test]
    fn the_flipped_rule_changes_nothing_for_the_readings_that_were_never_refused() {
        // The same private runner with the same rule that is in force gives the public
        // runner's answers, so the flipped tests above exercise real code paths.
        for backend in
            [HeadBackendReading::NoFile, plc("plc-sim"), unreadable(), not_opened(), no_answer()]
        {
            let public = run(backend.clone(), &[]);
            let private = {
                let log: RefCell<Vec<(ControllerId, String)>> = RefCell::new(Vec::new());
                let report = run_soft_stop_with(
                    &encode_soft_stop_all(),
                    || backend.clone(),
                    |c, bytes| {
                        log.borrow_mut().push((c, String::from_utf8(bytes.to_vec()).unwrap()));
                        Ok::<(), String>(())
                    },
                    HeadBackendReading::head_is_not_the_vendor_board,
                );
                (report, log.into_inner())
            };
            assert_eq!(public, private, "{backend:?}");
        }
    }

    #[test]
    fn the_plc_line_is_the_one_the_console_showed_except_for_the_spelling_of_the_leg_word() {
        // The whole line, as a literal, so that rebuilding build_text from the outcome
        // cannot change a word of it. The one difference from before the combined review
        // is "SENT NOT CONFIRMED" for "SENT, NOT CONFIRMED" (item g1-32).
        let (r, _) = run(plc("plc-sim"), &[]);
        assert_eq!(
            r.text,
            "STOP PARTIAL \u{2014} THE HEAD WAS NOT STOPPED. Sent to the gantry board: \
             (101n 102n 106r). NOT SENT to the head: head-backend.json says plc-sim, so the \
             vendor head board's 106r was refused, and this console has no stop for the head \
             PLC (pending decision 16). Stop legs: 0 of 3 acknowledged, 1 of 3 sent; motion \
             controller: NOT SENT; gantry board: SENT NOT CONFIRMED; head: NOT SENT. USE THE \
             E-STOP: it is single-channel, has no external device monitoring and no guard \
             interlock, needs a person, and is the only stop known to reach all three \
             controllers. 106r on the gantry board is inferred from the vendor's limit \
             handler, not captured, and its effect on a Z lift is unproven."
        );
    }

    #[test]
    fn the_file_is_read_after_the_gantry_frames_and_once() {
        // A two-head-step list proves "once"; the first three sends prove "not before".
        let steps = vec![
            SequenceStep {
                controller: ControllerId::Gantry,
                payload: "101n".to_owned(),
                what: "t",
                pause: std::time::Duration::ZERO,
            },
            SequenceStep {
                controller: ControllerId::Gantry,
                payload: "106r".to_owned(),
                what: "t",
                pause: std::time::Duration::ZERO,
            },
            SequenceStep {
                controller: ControllerId::Head,
                payload: "106r".to_owned(),
                what: "t",
                pause: std::time::Duration::ZERO,
            },
            SequenceStep {
                controller: ControllerId::Head,
                payload: "106r".to_owned(),
                what: "t",
                pause: std::time::Duration::ZERO,
            },
        ];
        let reads = Cell::new(0usize);
        let seen: RefCell<Vec<(ControllerId, usize)>> = RefCell::new(Vec::new());
        let r = run_soft_stop(
            &steps,
            || {
                reads.set(reads.get() + 1);
                HeadBackendReading::NoFile
            },
            |c, _| {
                seen.borrow_mut().push((c, reads.get()));
                Ok::<(), String>(())
            },
        );
        assert_eq!(reads.get(), 1, "read once");
        let seen = seen.into_inner();
        assert_eq!(seen.len(), 4);
        for (c, reads_so_far) in &seen[..2] {
            assert_eq!(*c, ControllerId::Gantry);
            assert_eq!(*reads_so_far, 0, "the file is not read before a gantry frame");
        }
        assert_eq!(seen[2].1, 1);
        assert_eq!(r.sent.len(), 4);
    }

    #[test]
    fn a_stop_with_no_head_step_never_reads_the_file() {
        let steps: Vec<SequenceStep> = encode_soft_stop_all()
            .into_iter()
            .filter(|s| s.controller == ControllerId::Gantry)
            .collect();
        let reads = Cell::new(0usize);
        let r = run_soft_stop(
            &steps,
            || {
                reads.set(reads.get() + 1);
                plc("plc-sim")
            },
            |_, _| Ok::<(), String>(()),
        );
        assert_eq!(reads.get(), 0);
        assert!(r.refused.is_empty());
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::NotSent);
    }

    #[test]
    fn a_failed_gantry_frame_does_not_stop_the_rest_and_the_old_partial_line_is_used() {
        let (r, log) = run(HeadBackendReading::NoFile, &["101n"]);
        assert_eq!(log, all_four(), "every step is attempted");
        assert_eq!(r.sent, ["102n", "106r", "106r"]);
        assert_eq!(r.failed, ["101n to Gantry: boom"]);
        assert_eq!(
            r.text,
            "STOP PARTIAL \u{2014} sent (102n 106r 106r); FAILED (101n to Gantry: boom). \
             USE THE E-STOP."
        );
        assert!(!r.every_step_sent());
        assert_eq!(r.legs.leg(StopLegId::GantryBoard).outcome(), LegOutcome::NotSent);
        assert!(r.legs.leg(StopLegId::GantryBoard).why().contains("1 of 3"));
        // Two of the three gantry frames did leave, and the leg is still NOT SENT and is
        // not counted: the contract counts whole legs (combined review, item r1-49).
        assert_eq!(r.legs.sent(), 1);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(
            r.legs.leg(StopLegId::Head).why(),
            "the head board frame left this PC; the head board acknowledges nothing"
        );
        assert_eq!(
            r.legs.leg(StopLegId::GantryBoard).why(),
            "1 of 3 gantry board frames did not leave this PC"
        );
    }

    #[test]
    fn a_failed_head_frame_under_vendor_udp_is_a_not_sent_head_leg() {
        let (r, _) = run(HeadBackendReading::NoFile, &["106r"]);
        // Both 106r sends fail here (the fake keys on the payload), so the gantry leg also
        // misses one frame.
        assert_eq!(r.failed.len(), 2);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::NotSent);
        assert_eq!(r.legs.leg(StopLegId::Head).why(), "the head board frame did not leave this PC");
    }

    #[test]
    fn under_a_plc_backend_a_gantry_failure_is_reported_too() {
        let (r, log) = run(plc("plc-sim"), &["102n"]);
        assert_eq!(log.len(), 3);
        assert_eq!(r.failed, ["102n to Gantry: boom"]);
        assert!(r.text.contains("FAILED (102n to Gantry: boom)"), "{}", r.text);
        assert!(r.text.contains("THE HEAD WAS NOT STOPPED"), "{}", r.text);
        assert_eq!(r.legs.sent(), 0);
        assert!(r.text.contains("0 of 3 sent"), "{}", r.text);
    }

    #[test]
    fn under_a_plc_backend_with_nothing_sent_the_line_says_none() {
        let (r, _) = run(plc("plc-sim"), &["101n", "102n", "106r"]);
        assert!(r.sent.is_empty());
        assert!(r.text.contains("Sent to the gantry board: (none)"), "{}", r.text);
    }

    #[test]
    fn the_legs_json_has_the_servers_shape() {
        let (r, _) = run(plc("plc-sim"), &[]);
        let j = stop_legs_json(&r.legs);
        assert!(j.starts_with(r#"{"zmc":{"st":"NOT SENT","why":""#), "{j}");
        assert!(
            j.contains(r#""gantry":{"st":"SENT NOT CONFIRMED","why":"all 3 gantry board frames"#),
            "{j}"
        );
        assert!(j.contains(r#""head":{"st":"NOT SENT","why":""#), "{j}");
        assert!(j.ends_with(r#""acknowledged":0,"sent":1,"total":3}"#), "{j}");
    }

    #[test]
    fn the_legs_json_parses_and_its_fields_are_the_legs() {
        // Combined review, item r1-48: the shape test above uses starts_with / contains /
        // ends_with only, so a missing comma (invalid JSON) kept the suite green, and the
        // page's `r.json().catch(() => ({}))` would have swallowed it.
        let (r, _) = run(plc("plc-sim"), &[]);
        let j = stop_legs_json(&r.legs);
        let v: serde_json::Value = serde_json::from_str(&j).unwrap_or_else(|e| panic!("{e}: {j}"));
        let obj = v.as_object().expect("one object");
        let mut keys: Vec<&str> = obj.keys().map(String::as_str).collect();
        keys.sort_unstable();
        assert_eq!(keys, ["acknowledged", "gantry", "head", "sent", "total", "zmc"], "{j}");
        for (key, id) in [
            ("zmc", StopLegId::MotionController),
            ("gantry", StopLegId::GantryBoard),
            ("head", StopLegId::Head),
        ] {
            let leg = obj[key].as_object().unwrap_or_else(|| panic!("{key} is an object: {j}"));
            assert_eq!(leg.len(), 2, "{key}: st and why only: {j}");
            assert_eq!(leg["st"], r.legs.leg(id).outcome().st(), "{key}");
            assert_eq!(leg["why"], r.legs.leg(id).why(), "{key}");
        }
        assert_eq!(obj["zmc"]["st"], "NOT SENT");
        assert_eq!(obj["gantry"]["st"], "SENT NOT CONFIRMED");
        assert_eq!(obj["head"]["st"], "NOT SENT");
        assert_eq!(obj["acknowledged"], 0);
        assert_eq!(obj["sent"], 1);
        assert_eq!(obj["total"], 3);
        assert!(obj["head"]["why"].as_str().unwrap().contains("pending decision 16"));
    }

    #[test]
    fn a_reason_with_quotes_backslashes_newlines_and_non_ascii_survives_the_json() {
        // A Windows path in a head leg's reason (file.display()) has backslashes, and a
        // reason may carry anything the file's name or an OS error carries.
        let nasty = "a \"quoted\" C:\\smt\\head-backend.json\nline two\ttab \u{1} \u{e9} \u{590d}";
        let leg = |o: LegOutcome| StopLeg::new(o, nasty);
        let legs = StopLegs::new(
            leg(LegOutcome::NotSent),
            leg(LegOutcome::SentNotConfirmed),
            leg(LegOutcome::NotSent),
            HeadKind::VendorBoard,
        )
        .unwrap();
        let j = stop_legs_json(&legs);
        let v: serde_json::Value = serde_json::from_str(&j).unwrap_or_else(|e| panic!("{e}: {j}"));
        for key in ["zmc", "gantry", "head"] {
            assert_eq!(v[key]["why"], nasty, "{key}: {j}");
        }
    }

    #[test]
    fn json_strings_are_escaped() {
        assert_eq!(json_string("a\"b\\c\nd\te\u{1}"), r#""a\"b\\c\nd\te\u0001""#);
    }

    // ---- regression review fixes (rust group): ranks 9, 10 and 36 ----

    #[test]
    fn the_head_leg_kind_follows_the_reading_whatever_the_sends_and_the_rule() {
        // Rank 36: the kind `build_legs` gives the head leg decides whether an
        // acknowledgement of the head leg is believed. Only a positive PLC reading is the
        // PLC's. A refactor that mapped `Plc` to the vendor board, or the other readings to
        // the PLC, changed no output before this test.
        let readings: [(&str, HeadBackendReading, HeadKind); 9] = [
            ("no file", HeadBackendReading::NoFile, HeadKind::VendorBoard),
            (
                "vendor-udp",
                HeadBackendReading::VendorUdp { file: PathBuf::from("hb.json") },
                HeadKind::VendorBoard,
            ),
            ("plc-sim", plc("plc-sim"), HeadKind::Plc),
            ("plc-bench", plc("plc-bench"), HeadKind::Plc),
            ("plc-t13", plc("plc-t13"), HeadKind::Plc),
            ("plc-machine", plc("plc-machine"), HeadKind::Plc),
            ("unreadable", unreadable(), HeadKind::VendorBoard),
            ("not opened", not_opened(), HeadKind::VendorBoard),
            ("no answer", no_answer(), HeadKind::VendorBoard),
        ];
        let fails: [&[&str]; 3] = [&[], &["106r"], &["101n", "102n", "106r"]];
        for (what, reading, want) in readings {
            for fail in fails {
                let (r, _) = run(reading.clone(), fail);
                assert_eq!(r.legs.head_kind(), want, "{what}, failing {fail:?}");
                let (r, _) = run_flipped(reading.clone(), fail);
                assert_eq!(r.legs.head_kind(), want, "{what}, failing {fail:?}, flipped rule");
            }
        }
    }

    #[test]
    fn a_read_that_did_not_come_back_sends_every_frame_and_does_not_say_a_file_is_present() {
        // Rank 9: a stalled path used to print "<file> is present but this console cannot
        // tell what it says", naming the bare default, on a machine with no such file.
        let (r, log) = run(no_answer(), &[]);
        assert_eq!(log, all_four(), "a stop is not dropped on a read that did not come back");
        assert!(r.refused.is_empty() && r.failed.is_empty());
        assert!(r.every_step_sent());
        assert_eq!(
            r.text,
            format!(
                "{OLD_OK} NOTE: the head backend file could not be read in time (reading it \
                 did not finish within 250 ms; the places looked in: \
                 /start/head-backend.json, /root/head-backend.json), so the head half was \
                 sent as under vendor-udp."
            )
        );
        for must_not in ["present", "cannot tell what it says"] {
            assert!(!r.text.contains(must_not), "{must_not:?} in {:?}", r.text);
        }
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.sent(), 2);
    }

    #[test]
    fn a_read_that_did_not_come_back_and_a_failed_head_send_do_not_say_it_was_sent() {
        let (r, log) = run(no_answer(), &["106r"]);
        assert_eq!(log, all_four(), "every step is attempted");
        assert!(r.text.starts_with("STOP PARTIAL"), "{}", r.text);
        assert!(r.text.contains("could not be read in time"), "{}", r.text);
        assert!(r.text.contains("attempted as under vendor-udp"), "{}", r.text);
        assert!(r.text.contains("1 of 1 head frames did not leave this PC"), "{}", r.text);
        assert!(!r.text.contains("was sent as under vendor-udp"), "{}", r.text);
        assert!(!r.text.contains("present"), "{}", r.text);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::NotSent);
    }

    #[test]
    fn a_read_with_no_places_says_so() {
        let none = HeadBackendReading::NoAnswer {
            places: Vec::new(),
            why: "the thread that reads it could not be started (test)".to_owned(),
        };
        let (r, log) = run(none, &[]);
        assert_eq!(log, all_four());
        assert!(r.text.contains("no place to look in was known"), "{}", r.text);
        assert!(r.text.contains("could not be started (test)"), "{}", r.text);
    }

    #[test]
    fn if_the_direction_were_flipped_a_read_that_did_not_come_back_refuses_and_says_so() {
        // The same path as the Unreadable one above, for the other "cannot tell". No public
        // call reaches it; the English is for the owner's review with the direction.
        let (r, log) = run_flipped(no_answer(), &[]);
        assert_eq!(
            log,
            vec![
                (ControllerId::Gantry, "101n".to_owned()),
                (ControllerId::Gantry, "102n".to_owned()),
                (ControllerId::Gantry, "106r".to_owned()),
            ],
            "no head frame leaves"
        );
        assert_eq!(r.refused, ["106r"]);
        for must in [
            "THE HEAD WAS NOT STOPPED",
            "the head backend file could not be read in time",
            "/start/head-backend.json, /root/head-backend.json",
            "USE THE E-STOP",
            "single-channel",
            "no external device monitoring",
            "no guard interlock",
            "needs a person",
            "0 of 3 acknowledged, 1 of 3 sent",
        ] {
            assert!(r.text.contains(must), "missing {must:?} in {:?}", r.text);
        }
        for must_not in ["STOP sent", "BOTH boards", "was sent as under vendor-udp", "present"] {
            assert!(!r.text.contains(must_not), "{must_not:?} in {:?}", r.text);
        }
        let head = r.legs.leg(StopLegId::Head);
        assert_eq!(head.outcome(), LegOutcome::NotSent);
        assert!(head.why().contains("could not be read in time"), "{}", head.why());
        assert!(head.why().contains("nothing was sent to the head"), "{}", head.why());
        assert!(!head.why().contains("present"), "{}", head.why());
    }

    #[test]
    fn a_stalled_path_with_no_file_anywhere_is_reported_as_such_end_to_end() {
        // The report's scenario with the real bounded reader: a default vendor-udp machine,
        // no head-backend.json, a path that does not answer. The four frames go out, and
        // the line names the places and does not claim that a file is there.
        let (release, hold) = std::sync::mpsc::channel::<()>();
        let places = vec![PathBuf::from("/slow/head-backend.json")];
        let pending = crate::head_backend::PendingHeadBackendRead::start(
            places,
            std::time::Duration::from_millis(40),
            move || {
                let _ = hold.recv();
                HeadBackendReading::NoFile
            },
        );
        let log: RefCell<Vec<(ControllerId, String)>> = RefCell::new(Vec::new());
        let r = run_soft_stop(
            &encode_soft_stop_all(),
            || pending.wait(),
            |c, bytes| {
                log.borrow_mut().push((c, String::from_utf8(bytes.to_vec()).unwrap()));
                Ok::<(), String>(())
            },
        );
        drop(release);
        assert_eq!(log.into_inner(), all_four());
        assert!(r.text.starts_with(OLD_OK), "{}", r.text);
        assert!(r.text.contains("/slow/head-backend.json"), "{}", r.text);
        assert!(r.text.contains("could not be read in time"), "{}", r.text);
        assert!(!r.text.contains("present"), "{}", r.text);
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    #[test]
    fn a_plc_file_with_two_byte_order_marks_still_sends_the_head_frame() {
        // Rank 10, end to end: the server refuses a file with two marks, so it drives no
        // head frame; the console must not drop the vendor head frame on the strength of
        // the name inside it.
        let dir = std::env::temp_dir()
            .join(format!("smt-link-soft-stop-{}-twomarks", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("head-backend.json");
        let mut bytes = vec![0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF];
        bytes.extend_from_slice(br#"{"schema":1,"head":{"backend":"plc-sim"},"plc":{},"link":{}}"#);
        std::fs::write(&file, &bytes).unwrap();
        let reading = crate::head_backend::read_head_backend(std::slice::from_ref(&file));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(matches!(reading, HeadBackendReading::Unreadable { .. }), "{reading:?}");
        let (r, log) = run(reading, &[]);
        assert_eq!(log, all_four(), "the head frame goes");
        assert!(r.refused.is_empty());
        assert!(r.text.starts_with(OLD_OK), "{}", r.text);
        assert!(r.text.contains("cannot tell what it says"), "{}", r.text);
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    // ---- re-review of fix chain 2 (rust group): item 6 ----

    // The helpers below are used by the unix-only tests that follow (a name below a regular
    // file and a symbolic link loop are not reproducible the same way on Windows, where the
    // first reads "not found"), so they are unix-only too and cannot be dead code on a
    // Windows build.

    /// A scratch directory under the system temp dir, removed on drop.
    #[cfg(unix)]
    struct Scratch(PathBuf);
    #[cfg(unix)]
    impl Scratch {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("smt-link-soft-stop-{}-{tag}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Scratch(dir)
        }
    }
    #[cfg(unix)]
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// Read `path` with the real reader, then run the real step list against a sender that
    /// records the frames: the console's STOP with the file named by `path`.
    #[cfg(unix)]
    fn stop_with_file_at(path: &std::path::Path) -> (SoftStopReport, Vec<(ControllerId, String)>) {
        let reading =
            crate::head_backend::read_head_backend(std::slice::from_ref(&path.to_owned()));
        run(reading, &[])
    }

    /// What the line must be for a head backend path that was never opened (item 6): every
    /// frame still goes, the old vendor line leads, and the NOTE names the path and says it
    /// could not be opened. It must not say that a file is present: none is.
    #[cfg(unix)]
    fn assert_the_path_could_not_be_opened(path: &std::path::Path, os_error: &str) {
        let (r, log) = stop_with_file_at(path);
        assert_eq!(log, all_four(), "a stop is not dropped on a path that cannot be opened");
        assert!(r.refused.is_empty() && r.failed.is_empty());
        assert!(r.every_step_sent());
        assert!(r.text.starts_with(OLD_OK), "{}", r.text);
        assert!(r.text.contains("NOTE:"), "{}", r.text);
        assert!(r.text.contains(&path.display().to_string()), "{}", r.text);
        assert!(r.text.contains("could not be opened"), "{}", r.text);
        assert!(r.text.contains(os_error), "{} lacks {os_error:?}", r.text);
        assert!(r.text.contains("so the head half was sent as under vendor-udp"), "{}", r.text);
        for must_not in ["present", "cannot tell what it says"] {
            assert!(!r.text.contains(must_not), "{must_not:?} in {:?}", r.text);
        }
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    #[cfg(unix)]
    #[test]
    fn a_path_below_a_regular_file_is_not_a_present_file_end_to_end() {
        // Re-review item 6, the report's ENOTDIR case built in a scratch directory (the
        // report used SMT_HEAD_BACKEND_FILE=/etc/hostname/head-backend.json): a default
        // vendor-udp machine, the path names no file, and the operator was told one is
        // present.
        let d = Scratch::new("enotdir");
        let plain = d.0.join("plain-file");
        std::fs::write(&plain, b"x").unwrap();
        assert_the_path_could_not_be_opened(&plain.join("head-backend.json"), "os error 20");
    }

    #[cfg(unix)]
    #[test]
    fn a_symbolic_link_loop_is_not_a_present_file_end_to_end() {
        // Re-review item 6, the ELOOP case: two links that point at each other.
        let d = Scratch::new("eloop");
        let (a, b) = (d.0.join("a"), d.0.join("b"));
        std::os::unix::fs::symlink(&b, &a).unwrap();
        std::os::unix::fs::symlink(&a, &b).unwrap();
        assert_the_path_could_not_be_opened(&a, "os error 40");
    }

    #[cfg(unix)]
    #[test]
    fn a_directory_in_place_of_the_file_is_still_a_present_file_that_cannot_be_read() {
        // The other side of item 6: "present" is said after a successful open. On unix the
        // open of a directory succeeds and the read fails, so something is there, and the
        // line that said so keeps saying so.
        let d = Scratch::new("isdir");
        let (r, log) = stop_with_file_at(&d.0);
        assert_eq!(log, all_four());
        assert!(r.text.starts_with(OLD_OK), "{}", r.text);
        let want =
            format!("{} is present but this console cannot tell what it says", d.0.display());
        assert!(r.text.contains(&want), "{}", r.text);
        assert!(
            r.text.contains("it could not be read (Is a directory (os error 21))"),
            "{}",
            r.text
        );
        assert!(!r.text.contains("could not be opened"), "{}", r.text);
    }

    #[test]
    fn a_path_that_could_not_be_opened_sends_every_frame_and_says_so_without_saying_present() {
        // Item 6 on the sent path, as a whole line: the old vendor line, then a NOTE that names
        // the path and the operating system's error. It parallels the line of a read that did
        // not come back, and it does not say that a file is there.
        let (r, log) = run(not_opened(), &[]);
        assert_eq!(log, all_four(), "a stop is not dropped on a path that cannot be opened");
        assert!(r.refused.is_empty() && r.failed.is_empty());
        assert!(r.every_step_sent());
        assert_eq!(
            r.text,
            format!(
                "{OLD_OK} NOTE: the head backend file /x/head-backend.json could not be opened \
                 (Not a directory (os error 20)), so the head half was sent as under vendor-udp."
            )
        );
        for must_not in ["present", "cannot tell what it says"] {
            assert!(!r.text.contains(must_not), "{must_not:?} in {:?}", r.text);
        }
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::SentNotConfirmed);
        assert_eq!(r.legs.sent(), 2);
        assert_eq!(r.legs.head_kind(), HeadKind::VendorBoard);
    }

    #[test]
    fn a_path_that_could_not_be_opened_and_a_failed_head_send_do_not_say_it_was_sent() {
        let (r, log) = run(not_opened(), &["106r"]);
        assert_eq!(log, all_four(), "every step is attempted");
        assert!(r.text.starts_with("STOP PARTIAL"), "{}", r.text);
        assert!(
            r.text.contains("could not be opened (Not a directory (os error 20))"),
            "{}",
            r.text
        );
        assert!(r.text.contains("attempted as under vendor-udp"), "{}", r.text);
        assert!(r.text.contains("1 of 1 head frames did not leave this PC"), "{}", r.text);
        assert!(!r.text.contains("was sent as under vendor-udp"), "{}", r.text);
        assert!(!r.text.contains("present"), "{}", r.text);
        assert_eq!(r.legs.leg(StopLegId::Head).outcome(), LegOutcome::NotSent);
    }

    #[test]
    fn if_the_direction_were_flipped_a_path_that_could_not_be_opened_refuses_and_says_so() {
        // The same path as the Unreadable and NoAnswer ones above, for the third "cannot
        // tell". No public call reaches it; the English is for the owner's review with the
        // direction.
        let (r, log) = run_flipped(not_opened(), &[]);
        assert_eq!(
            log,
            vec![
                (ControllerId::Gantry, "101n".to_owned()),
                (ControllerId::Gantry, "102n".to_owned()),
                (ControllerId::Gantry, "106r".to_owned()),
            ],
            "no head frame leaves"
        );
        assert_eq!(r.refused, ["106r"]);
        assert!(!r.every_step_sent());
        for must in [
            "THE HEAD WAS NOT STOPPED",
            "the head backend file /x/head-backend.json could not be opened",
            "(Not a directory (os error 20))",
            "USE THE E-STOP",
            "single-channel",
            "no external device monitoring",
            "no guard interlock",
            "needs a person",
            "0 of 3 acknowledged, 1 of 3 sent",
        ] {
            assert!(r.text.contains(must), "missing {must:?} in {:?}", r.text);
        }
        for must_not in ["STOP sent", "BOTH boards", "was sent as under vendor-udp", "present"] {
            assert!(!r.text.contains(must_not), "{must_not:?} in {:?}", r.text);
        }
        let head = r.legs.leg(StopLegId::Head);
        assert_eq!(head.outcome(), LegOutcome::NotSent);
        assert!(head.why().contains("could not be opened"), "{}", head.why());
        assert!(head.why().contains("/x/head-backend.json"), "{}", head.why());
        assert!(head.why().contains("nothing was sent to the head"), "{}", head.why());
        assert!(!head.why().contains("present"), "{}", head.why());
    }
}
