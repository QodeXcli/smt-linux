//! The fault catalogue the journal loads is generated from the contract, and this test
//! fails as soon as the two disagree.
//!
//! `journal_faults.json`, at the repository root beside the Python modules that load it,
//! is what the journal's store seeds its `fault_code` table from. It holds the policy
//! fingerprint and one row per `FaultCode`: number, name, severity, response, latch,
//! isolation and reset authority, exactly as `default_policy_table()` states them. serde
//! writes the contract's own enums, so the names cannot be mistyped. The earlier scratch
//! catalogue parsed `fault.rs` with regular expressions, and a reformat of that file would
//! have broken the parse without anyone noticing.
//!
//! The file is read with `include_str!`, at compile time. Neither this test nor
//! `smt-contract` touches the filesystem at run time (Axiom A0 holds).
//!
//! When the contract changes on purpose, the failing test prints the regenerated file:
//! paste it over `journal_faults.json`. A changed fingerprint means a policy row changed,
//! and `fault.rs` treats that as a change-request event, not a quiet edit.
//!
//! # ⚠ The journal is a record, not a safety function
//!
//! It stops nothing, prevents nothing and detects nothing in time. The machine's
//! protection is unchanged: a single-channel E-stop that needs a person; no external
//! device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
//! limit; racking (Y1 against Y2) undetected; no software stop reaches the head board's
//! Z lifts or rotations.
//!
//! The policy columns are the contract's policy for each code. They are never a record of
//! what the server did. The journal attaches a code to an event only where the code means
//! that event exactly: 902 `OperatorStopRequest` and 203 `AxisFollowingError`. It never
//! attaches 102 `LinkTimeout` to a ZMC link loss: the contract defines 102 as no valid frame
//! from the MCU, with an immediate-stop policy, while the server only clears
//! `gantry_enabled`. It never attaches 901 `HardwareEstop` either, because the E-stop input
//! is mapped to no controller and a press cannot be recorded.

use serde::{Deserialize, Serialize};
use smt_contract::fault::{
    default_policy_table, policy_table_fingerprint, FaultCode, FaultResponse, IsolationRule,
    LatchMode, ResetAuthority, Severity,
};

/// The checked-in catalogue, read at compile time.
const CHECKED_IN: &str = include_str!("../../journal_faults.json");

/// The file's header, one short line per entry so that it reads as a header in the JSON.
/// JSON has no comments, and every new journal file carries the not-a-safety-function
/// statement in its header.
const NOTE: &[&str] = &[
    "WARNING: the journal is a RECORD, not a safety function. It stops nothing, prevents",
    "nothing and detects nothing in time. The machine's protection is unchanged: a",
    "single-channel E-stop that needs a person; no external device monitoring (EDM); no",
    "guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2)",
    "undetected; no software stop reaches the head board's Z lifts or rotations.",
    "",
    "Fault codes for the SMT journal: its store seeds the fault_code table from this file.",
    "Generated from smt-contract (FaultCode::ALL and default_policy_table()). Do not edit by",
    "hand. To regenerate, run cargo test -p smt-contract --test journal_fault_catalogue and",
    "paste the text it prints over this file. A changed fingerprint means a policy row changed.",
    "",
    "severity, response, latch, isolation and reset are the contract's policy for each code.",
    "They are not a record of what webui-server.ps1 did, and the journal never shows them as",
    "one. The journal attaches a code to an event only where the code means that event",
    "exactly: 902 OperatorStopRequest for stop.software with data.via api/stop or",
    "homing_watch_stop, and 203 AxisFollowingError for the following_error safe state. It",
    "never attaches 102 LinkTimeout to a ZMC link loss, and never 901 HardwareEstop: the",
    "E-stop input is mapped to no controller, so a press cannot be recorded, and the journal",
    "has no E-stop event kind.",
];

/// What the generator writes. Field order is the order in the file.
#[derive(Serialize)]
struct Catalogue {
    note: &'static [&'static str],
    fingerprint: String,
    codes: Vec<CodeRow>,
}

/// One fault code with its policy row, in the contract's own types.
#[derive(Serialize, Deserialize, Debug, PartialEq)]
struct CodeRow {
    number: u16,
    name: FaultCode,
    severity: Severity,
    response: FaultResponse,
    latch: LatchMode,
    isolation: IsolationRule,
    reset: ResetAuthority,
}

/// What a reader of the checked-in file sees. The note is not read back.
#[derive(Deserialize)]
struct CheckedIn {
    fingerprint: String,
    codes: Vec<CodeRow>,
}

/// The catalogue text the contract implies today, ending in a newline.
fn regenerate() -> String {
    let table = default_policy_table();
    let mut codes: Vec<CodeRow> = FaultCode::ALL
        .iter()
        .map(|&code| {
            let policy = table
                .iter()
                .find(|p| p.code == code)
                .unwrap_or_else(|| panic!("{code:?} has no row in default_policy_table()"));
            CodeRow {
                number: code.number(),
                name: code,
                severity: policy.severity,
                response: policy.response,
                latch: policy.latch,
                isolation: policy.isolation,
                reset: policy.reset,
            }
        })
        .collect();
    codes.sort_by_key(|row| row.number);
    let catalogue = Catalogue {
        note: NOTE,
        fingerprint: format!("{:016x}", policy_table_fingerprint(&table)),
        codes,
    };
    let mut text = serde_json::to_string_pretty(&catalogue).expect("the catalogue serialises");
    text.push('\n');
    text
}

fn checked_in() -> CheckedIn {
    serde_json::from_str(CHECKED_IN).expect("journal_faults.json parses as the catalogue")
}

#[test]
fn checked_in_catalogue_matches_the_contract() {
    let expected = regenerate();
    // A Windows checkout with core.autocrlf rewrites LF as CRLF. That is not a change.
    let actual = CHECKED_IN.replace("\r\n", "\n");
    assert!(
        actual == expected,
        "journal_faults.json does not match smt-contract (FaultCode::ALL and \
         default_policy_table()).\nIf the contract change is intended, replace the whole \
         file with the text between the markers.\n\
         ----- 8< journal_faults.json -----\n{expected}----- >8 -----\n"
    );
}

#[test]
fn the_codes_the_journal_maps_exist_with_these_names() {
    // The only two exact mappings the journal makes. A rename or a renumber here must
    // reach the journal's store, so it fails here first.
    assert_eq!(FaultCode::OperatorStopRequest.number(), 902);
    assert_eq!(FaultCode::AxisFollowingError.number(), 203);
    let file = checked_in();
    for (number, name) in [(902_u16, "OperatorStopRequest"), (203, "AxisFollowingError")] {
        let row = file
            .codes
            .iter()
            .find(|row| row.number == number)
            .unwrap_or_else(|| panic!("journal_faults.json has no code {number}"));
        assert_eq!(
            serde_json::to_value(row.name).expect("a fault code serialises"),
            serde_json::Value::from(name),
            "code {number} must be named {name} in journal_faults.json"
        );
    }
}

#[test]
fn every_code_appears_once_with_its_number_and_the_fingerprint_is_hex() {
    let file = checked_in();
    let numbers: Vec<u16> = file.codes.iter().map(|row| row.number).collect();
    let expected: Vec<u16> = FaultCode::ALL.iter().map(|code| code.number()).collect();
    assert_eq!(numbers, expected, "one row per FaultCode, in number order");
    for row in &file.codes {
        assert_eq!(row.name.number(), row.number, "{:?} carries the wrong number", row.name);
    }
    assert_eq!(file.fingerprint.len(), 16);
    assert!(file.fingerprint.chars().all(|c| c.is_ascii_digit() || ('a'..='f').contains(&c)));
    assert_eq!(
        u64::from_str_radix(&file.fingerprint, 16).ok(),
        Some(policy_table_fingerprint(&default_policy_table())),
        "the fingerprint is the one the machine profile freezes"
    );
}

#[test]
fn the_note_keeps_every_standing_residual() {
    // ⚠ These phrases may change only to track a hardware change recorded in
    // docs/SAFETY-RESIDUALS.md first. A tidier note is not a reason to drop one.
    let note = NOTE.join(" ");
    for phrase in [
        "RECORD, not a safety function",
        "stops nothing, prevents nothing and detects nothing in time",
        "single-channel E-stop that needs a person",
        "no external device monitoring (EDM)",
        "no guard interlock",
        "no controller- or drive-enforced travel limit",
        "racking (Y1 against Y2) undetected",
        "no software stop reaches the head board's Z lifts or rotations",
        "never attaches 102 LinkTimeout to a ZMC link loss",
        "has no E-stop event kind",
    ] {
        assert!(note.contains(phrase), "the catalogue note must say: {phrase}");
    }
}
