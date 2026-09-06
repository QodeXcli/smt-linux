//! Analyse a raw serial capture and report what it reveals about the protocol.
//!
//! ```sh
//! cargo run --example analyse-capture -- capture-host-to-mcu.bin
//! ```
//!
//! Input is a raw byte dump of **one direction** of the RS-232 link. Not hex text, not
//! a `.csv` export with timestamps — raw bytes. See `docs/CAPTURE-GUIDE.md` for how to
//! produce one.
//!
//! This is an offline analysis tool. It touches no hardware, and its output is a
//! hypothesis with the evidence attached, to be reviewed by a person before any of it is
//! frozen into a machine profile.

use smt_protocol::opcode::CommandId;
use smt_protocol::oracle::{analyse, OracleVerdict, Warning};
use std::process::ExitCode;

fn main() -> ExitCode {
    let Some(path) = std::env::args().nth(1) else {
        eprintln!("usage: analyse-capture <capture.bin>");
        eprintln!();
        eprintln!("The capture must be raw bytes from one direction of the RS-232 link.");
        return ExitCode::FAILURE;
    };

    let bytes = match std::fs::read(&path) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("cannot read {path}: {e}");
            return ExitCode::FAILURE;
        }
    };

    let report = analyse(&bytes);

    println!("capture: {path} ({} bytes)", report.total_bytes);
    println!();

    println!("checksum candidates, best first:");
    println!("  {:<24} {:>7}  {:>9}  {:>10}", "strategy", "frames", "coverage", "mean len");
    for score in &report.scores {
        println!(
            "  {:<24} {:>7}  {:>8.1}%  {:>10.1}",
            format!("{}/{}", score.strategy.algorithm.name(), score.strategy.span.name()),
            score.frames,
            score.coverage * 100.0,
            score.mean_frame_len,
        );
    }
    println!();

    match &report.verdict {
        OracleVerdict::Determined { strategy, margin } => {
            println!(
                "VERDICT: {}/{}  (margin {:.0}% ahead of the runner-up)",
                strategy.algorithm.name(),
                strategy.span.name(),
                margin * 100.0,
            );
        }
        OracleVerdict::Ambiguous { tied, frames } => {
            println!(
                "VERDICT: ambiguous — {} strategies each decoded {frames} frames:",
                tied.len()
            );
            for s in tied {
                println!("  - {}/{}", s.algorithm.name(), s.span.name());
            }
            println!(
                "  A longer capture, or one exercising more distinct payloads, will separate them."
            );
        }
        OracleVerdict::Inconclusive { detail } => {
            println!("VERDICT: inconclusive — {detail}");
        }
    }
    println!();

    if !report.payload_lengths.is_empty() {
        println!("payload lengths observed per command:");
        for (command, lengths) in &report.payload_lengths {
            let id = CommandId(*command);
            let name = id.documented_name().unwrap_or("(undocumented)");
            let detail: Vec<String> =
                lengths.iter().map(|(len, n)| format!("{len}B x{n}")).collect();
            println!("  0x{command:02X} {name:<20} {}", detail.join(", "));
        }
        println!();
    }

    println!("suggested payload length table: {} command(s)", report.suggested_table.known_count());
    match report.axis_encoding {
        Some(enc) => println!("axis sub-ID encoding: {}", enc.name()),
        None => {
            println!("axis sub-ID encoding: undetermined (capture must exercise all four axes)")
        }
    }
    println!();

    if report.warnings.is_empty() {
        println!("no warnings.");
    } else {
        println!("warnings:");
        for w in &report.warnings {
            match w {
                Warning::VariableLength { command, lengths } => println!(
                    "  ! 0x{:02X} has {} different payload lengths — a length table cannot \
                     cover it, or the checksum verdict is still wrong",
                    command.0,
                    lengths.len()
                ),
                Warning::TrailerInsidePayload { command, frames } => println!(
                    "  ! 0x{:02X}: {frames} frame(s) carry 0D 0A inside the payload. The \
                     framing hazard is real in this traffic; a length table is mandatory",
                    command.0
                ),
                Warning::LowCoverage { coverage } => println!(
                    "  ! only {:.1}% of the capture was framed — noise, wrong baud rate, \
                     or both link directions mixed together?",
                    coverage * 100.0
                ),
                Warning::UnrecognisedAxisEncoding { observed } => {
                    println!("  ! MOVE_AXIS sub-IDs {observed:02X?} fit no candidate axis encoding")
                }
                Warning::UndocumentedCommands { commands } => {
                    println!("  ! commands not in the legacy report: {commands:02X?}")
                }
            }
        }
    }
    println!();
    println!(
        "conclusive enough to build a length table from: {}",
        if report.is_conclusive() { "yes" } else { "NO — see above" }
    );

    ExitCode::SUCCESS
}
