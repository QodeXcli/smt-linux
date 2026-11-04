//! Pins how the console's STOP route is wired (head-backend step S15).
//!
//! The console is a binary with no test seam of its own, and its STOP route is the one
//! place where the refusal of the head half has to actually be called. `soft_stop` is
//! tested on its own; this test reads the route's text and fails if the route goes back to
//! sending the head `106r` without asking the backend file, or if the warnings that stood
//! in the route's text are removed.
//!
//! It is a text pin, like the pins the project's PowerShell tests keep on stop-path
//! functions: it shows that the route is written the way the entry in
//! `docs/SAFETY-RESIDUALS.md` (step S15) says, not that a stop reaches anything. ⚠ The
//! E-stop is single-channel, has no external device monitoring and no guard interlock,
//! and needs a person; nothing here is a safety function.

const CONSOLE: &str = include_str!("../src/bin/console.rs");

/// The text of the `POST /api/stop` arm of the console's `route`.
fn stop_arm() -> &'static str {
    let start = CONSOLE.find("(\"POST\", \"/api/stop\") => {").expect("the stop arm exists");
    let rest = &CONSOLE[start..];
    let end = rest.find("(\"POST\", \"/api/sequence\")").expect("the next arm exists");
    &rest[..end]
}

#[test]
fn the_stop_route_runs_the_stop_through_the_backend_aware_runner() {
    let arm = stop_arm();
    assert!(
        arm.contains("run_soft_stop(&encode_soft_stop_all(), read_head_backend_here,"),
        "{arm}"
    );
    assert!(arm.contains("s.stop_legs = Some(report.legs);"), "{arm}");
    assert!(arm.contains("s.last = report.text.clone();"), "{arm}");
}

#[test]
fn the_stop_route_no_longer_loops_over_the_steps_itself() {
    // A bare loop over encode_soft_stop_all() would send the head 106r under every
    // backend, which is what this step removes.
    let arm = stop_arm();
    assert!(!arm.contains("for step in encode_soft_stop_all()"), "{arm}");
    assert!(!arm.contains("send_raw(step.controller"), "{arm}");
}

#[test]
fn the_status_code_follows_every_step_having_left_this_pc() {
    // A refused head step is a stop that did not go out in full: not a 200.
    let arm = stop_arm();
    assert!(
        arm.contains(
            "let code = if report.every_step_sent() { \"200 OK\" } else { \"502 Bad Gateway\" };"
        ),
        "{arm}"
    );
}

#[test]
fn the_warnings_in_the_stop_route_stay() {
    let arm = stop_arm();
    for must in [
        "A stop is never refused, armed or not.",
        "// \u{26a0} Every step is attempted even if an earlier one fails.",
        "// \u{26a0} The E-stop is single-channel, has no external device monitoring and no",
        "pending decision 16",
    ] {
        assert!(arm.contains(must), "the stop route lost {must:?}: {arm}");
    }
}

#[test]
fn the_status_carries_the_stop_legs() {
    assert!(CONSOLE.contains("\"last\":{},\"stop_legs\":{}}}"));
    assert!(CONSOLE
        .contains("s.stop_legs.as_ref().map_or_else(|| \"null\".to_owned(), stop_legs_json)"));
}

#[test]
fn only_the_stop_route_runs_the_soft_stop() {
    // The console's other routes to the head are not changed by step S15 (open item 1 of
    // the entry); this pins that the runner is called from exactly one place.
    assert_eq!(CONSOLE.matches("run_soft_stop(").count(), 1);
}
