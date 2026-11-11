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
//! `docs/SAFETY-RESIDUALS.md` (step S15, and the combined review fixes of 2026-11-05)
//! says, not that a stop reaches anything. ⚠ The E-stop is single-channel, has no external
//! device monitoring and no guard interlock, and needs a person; nothing here is a safety
//! function.

const CONSOLE: &str = include_str!("../src/bin/console.rs");

/// The text of the `POST /api/stop` arm of the console's `route`.
fn stop_arm() -> &'static str {
    let start = CONSOLE.find("(\"POST\", \"/api/stop\") => {").expect("the stop arm exists");
    let rest = &CONSOLE[start..];
    let end = rest.find("(\"POST\", \"/api/sequence\")").expect("the next arm exists");
    &rest[..end]
}

/// The text of the route with every run of white space made one space, so that a pin does
/// not depend on where rustfmt breaks a line.
fn squeezed(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The comment lines of the route, with the `//` and the line breaks taken out, joined by
/// one space. A pin on this text sees a comment whole, not its first line only.
fn comment_text(arm: &str) -> String {
    arm.lines()
        .filter_map(|l| l.trim_start().strip_prefix("//"))
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

#[test]
fn the_stop_route_runs_the_stop_through_the_backend_aware_runner() {
    let arm = stop_arm();
    let flat = squeezed(arm);
    assert!(
        flat.contains(
            "run_soft_stop( &encode_soft_stop_all(), || pending_backend.wait(), |c, p| s.link.send_raw(c, p), );"
        ),
        "{arm}"
    );
    assert!(arm.contains("s.stop_legs = Some(report.legs);"), "{arm}");
    assert!(arm.contains("s.last = report.text.clone();"), "{arm}");
}

#[test]
fn the_head_backend_file_is_read_on_a_thread_started_before_the_state_lock() {
    // Combined review, item r1-27: before, the runner called an unbounded file read while
    // this route held the state lock, and a stalled path held up the head frame, the status
    // route and a second click. The read is started before the lock, and the runner is
    // handed the bounded wait, not the unbounded reader.
    let arm = stop_arm();
    let start = arm.find("start_head_backend_read_here()").expect("the read is started here");
    let lock = arm.find("state.lock()").expect("the route takes the state lock");
    assert!(start < lock, "the read must be started before the state lock is taken: {arm}");
    assert!(!arm.contains("read_head_backend_here"), "the unbounded reader is not used: {arm}");
    assert!(!arm.contains("read_head_backend("), "no direct file read in the route: {arm}");
    assert!(
        CONSOLE.contains("use smt_link::head_backend::start_head_backend_read_here;"),
        "the console imports the bounded start"
    );
    assert!(
        !CONSOLE.contains("use smt_link::head_backend::read_head_backend_here;"),
        "the console does not import the unbounded reader"
    );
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
fn the_warning_comments_in_the_stop_route_are_pinned_whole() {
    // Combined review, item r1-47: the test above pinned the first line of each warning, so
    // the lines after it could be deleted or softened and the suite stayed green. These pin
    // the complete comments, with the line breaks and the `//` taken out, and then the three
    // phrases that matter on their own.
    let comment = comment_text(stop_arm());
    for must in [
        "\u{26a0} Every step is attempted even if an earlier one fails. A stop that gives up \
         halfway because one link is down is the worst possible behaviour for this button: \
         the other board is still moving and nothing was said about it.",
        "\u{26a0} The E-stop is single-channel, has no external device monitoring and no guard \
         interlock, and needs a person; it is the only stop known to reach all three \
         controllers. This is a host check on a file, not a safety function.",
        "guard interlock",
        "needs a person",
        "not a safety function",
        "the only stop known to reach all three controllers",
    ] {
        assert!(comment.contains(must), "the stop route's comments lost {must:?}: {comment}");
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

/// The text of the inline page between two markers, for the pins on what the page tells the
/// operator.
fn page_between(from: &str, to: &str) -> &'static str {
    let start = CONSOLE.find(from).unwrap_or_else(|| panic!("the page has {from:?}"));
    let rest = &CONSOLE[start..];
    let end = rest.find(to).unwrap_or_else(|| panic!("the page has {to:?} after {from:?}"));
    &rest[..end]
}

#[test]
fn the_page_does_not_say_the_stop_button_always_sends_106r_to_both_boards() {
    // Combined review, item r1-46: "The vendor answers all five by sending 106r to both
    // boards, and so does the STOP button here" was true before step S15 and is false
    // once head-backend.json names a plc-* backend.
    let note = squeezed(page_between(
        "<strong>The board reports hardware limits.</strong>",
        "Five links where",
    ));
    assert!(!note.contains("and so does the STOP button here"), "{note}");
    for must in [
        "The vendor answers all five by sending <code>106r</code> to both boards.",
        "The STOP button here does the same only while the head is the vendor head board",
        "<code>head-backend.json</code>",
        "<code>vendor-udp</code>",
        "names a <code>plc-*</code> backend",
        "gantry board alone",
        "<strong>does not stop the head</strong>",
        "Last action line says so",
        "a file it cannot understand leaves the head <code>106r</code> sent",
    ] {
        assert!(note.contains(must), "the page's note lost {must:?}: {note}");
    }
}
