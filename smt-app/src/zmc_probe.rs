//! `smt zmc-probe` — read the controller, command nothing.
//!
//! ## Why a read-only command is the next step, and not a live move
//!
//! `docs/zmc-motion.md` ends in an ordered commissioning list whose first instruction is
//! to **diff this project's command strings against `ZDevelop`'s own terminal before a
//! controller sees them**, because the ZBasic grammar here was checked against Zmotion's
//! published documentation rather than quoted from a manual anyone in this repository can
//! open. This command is that diff, run from the real binary over the real library: every
//! string it sends is printed beside the controller's reply.
//!
//! It is also the only live thing this software can honestly do today.
//! `smt_link::zmc::gantry::LivePermit` gates motion on a **measured** pulses/mm, a
//! **confirmed** axis map, Y gears **proven** identical and a named operator's
//! acknowledgement of the safety residuals — and `CLAUDE.md` records that the scale is
//! unmeasured and the gantry's racking undetected. A live-motion subcommand added today
//! would refuse on every run; a read-only probe answers the questions those preconditions
//! are waiting on.
//!
//! ## ⚠⚠ Safety
//!
//! Single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person**. `SafetyResidual::AS_BUILT` is unchanged by this file.
//!
//! ⚠ Every command this module constructs is a [`ZmcCommand::Query`](smt_link::zmc::ZmcCommand::Query) or a
//! [`ZmcCommand::SystemQuery`](smt_link::zmc::ZmcCommand::SystemQuery), both of which `ZmcCommand::is_motive` reports as false,
//! and a test asserts that over the whole transcript. But a controller that is already
//! running a stored `BAS` program is moving regardless of what this host sends, so a
//! probe is not a guarantee of a still machine — only of a still *host*.

use serde::{Deserialize, Serialize};

use smt_link::zmc::zbasic::{AxisParam, ZmcAxis, ZmcCommand, ZmcConsole};

/// Every per-axis parameter the probe reads, in the order it reads them.
const AXIS_PARAMS: [AxisParam; 15] = [
    AxisParam::Atype,
    AxisParam::Units,
    AxisParam::Dpos,
    AxisParam::Mpos,
    AxisParam::AxisStatus,
    AxisParam::AxisEnable,
    AxisParam::Idle,
    AxisParam::Speed,
    AxisParam::Accel,
    AxisParam::Decel,
    AxisParam::FsLimit,
    AxisParam::RsLimit,
    AxisParam::Creep,
    AxisParam::FwdIn,
    AxisParam::RevIn,
];

/// One command and what came back.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProbeLine {
    /// The exact string sent — this is what gets diffed against `ZDevelop`.
    pub sent: String,
    /// The reply, trimmed, or the error in operator language.
    pub got: String,
    /// Whether the call succeeded.
    pub ok: bool,
}

/// What the controller said about itself.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ZmcProbeSummary {
    /// Which controller was read.
    pub address: String,
    /// Whether a link was established at all.
    pub linked: bool,
    /// Why not, when it was not. Also carries the platform refusal on a non-Windows host.
    pub link_error: Option<String>,
    /// `?*VERSION`, as the controller spelled it.
    pub version: Option<String>,
    /// Every command sent and its reply, in order.
    pub transcript: Vec<ProbeLine>,
    /// Reads that failed, rendered.
    pub errors: Vec<String>,
    /// ⚠ Notes the operator has to act on, not findings the software resolved.
    pub notes: Vec<String>,
}

/// Read a controller through an already-open console.
///
/// Generic over [`ZmcConsole`], so the simulated controller exercises this on every
/// platform and the real one adds no untested path.
pub fn probe<C: ZmcConsole>(address: &str, console: &mut C) -> ZmcProbeSummary {
    let mut out = ZmcProbeSummary {
        address: address.to_string(),
        linked: true,
        ..ZmcProbeSummary::default()
    };

    let run = |out: &mut ZmcProbeSummary, cmd: ZmcCommand, console: &mut C| -> Option<String> {
        let sent = cmd.render();
        match console.execute(&cmd) {
            Ok(got) => {
                out.transcript.push(ProbeLine { sent, got: got.clone(), ok: true });
                Some(got)
            }
            Err(e) => {
                let got = e.to_string();
                out.errors.push(format!("{sent}: {got}"));
                out.transcript.push(ProbeLine { sent, got, ok: false });
                None
            }
        }
    };

    out.version = run(&mut out, ZmcCommand::SystemQuery { verb: "*VERSION" }, console);

    for n in 0..ZmcAxis::COUNT {
        let Some(axis) = ZmcAxis::new(n) else { continue };
        for param in AXIS_PARAMS {
            run(&mut out, ZmcCommand::Query { param, axis }, console);
        }
    }

    out.notes.push(
        "⚠ Diff every string above against ZDevelop's own terminal before any live move: \
         this project's ZBasic grammar was checked against Zmotion's published \
         documentation, not quoted from a manual in this repository."
            .into(),
    );
    out.notes.push(
        "⚠ A read proves the link and the grammar. It proves nothing about the wire: the \
         vendor gantry board's pulse headers come off before the ZMC's go on, and whether \
         that has happened is not visible from here."
            .into(),
    );
    out.notes.push(
        "⚠⚠ Safety residuals stand: single-channel wiring, no external device monitoring, \
         no guard interlock, and the E-stop needs a person."
            .into(),
    );

    out
}

/// The summary for a link that could not be opened.
pub fn not_linked(address: &str, why: String) -> ZmcProbeSummary {
    ZmcProbeSummary {
        address: address.to_string(),
        linked: false,
        link_error: Some(why),
        ..ZmcProbeSummary::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_link::zmc::SimulatedZmc;

    #[test]
    fn the_probe_reads_four_axes_and_commands_nothing() {
        let mut sim = SimulatedZmc::new();
        let out = probe("192.168.0.11", &mut sim);

        assert!(out.linked);
        assert!(out.errors.is_empty(), "{:?}", out.errors);
        // One version query plus fifteen parameters on each of four axes.
        assert_eq!(out.transcript.len(), 1 + 15 * 4);
        assert!(out.transcript.iter().all(|l| l.ok));

        // The claim this module's docs make, asserted over the whole transcript.
        assert!(
            sim.transcript().iter().all(|t| !t.motive),
            "a read-only probe must send nothing motive"
        );
    }

    #[test]
    fn the_probe_reports_the_as_found_axis_type_and_the_residuals() {
        let mut sim = SimulatedZmc::new();
        let out = probe("192.168.0.11", &mut sim);

        let atype =
            out.transcript.iter().find(|l| l.sent == "?ATYPE(0)").expect("axis 0's type is read");
        assert_eq!(atype.got, "7");
        assert!(out.notes.iter().any(|n| n.contains("E-stop needs a person")));
        assert!(out.notes.iter().any(|n| n.contains("ZDevelop")));
    }

    #[test]
    fn a_dead_link_is_reported_as_failures_and_not_as_an_empty_controller() {
        let mut sim = SimulatedZmc::new();
        sim.drop_link();
        let out = probe("192.168.0.11", &mut sim);

        assert!(out.version.is_none());
        assert_eq!(out.errors.len(), out.transcript.len());
        assert!(out.transcript.iter().all(|l| !l.ok));
    }

    #[test]
    fn a_platform_that_cannot_link_says_so_rather_than_reporting_nothing() {
        let out = not_linked("192.168.0.11", "needs a 64-bit Windows host".into());
        assert!(!out.linked);
        assert!(out.link_error.as_deref().unwrap_or_default().contains("Windows"));
        assert!(out.transcript.is_empty());
    }
}
