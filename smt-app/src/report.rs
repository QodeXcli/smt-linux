//! The structured report every subcommand produces.
//!
//! One shape, rendered two ways: human-readable text for the terminal and JSON for
//! tooling. The report is deliberately *complete* rather than terse — on a machine whose
//! only non-software stop needs a person to press it, the list of what is blocking a real
//! run is the most important thing the app can print, and it is never abbreviated.

use serde::{Deserialize, Serialize};

/// A gate's verdict: something that must be true before the machine may move for real.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GateVerdict {
    /// Short stable name, e.g. `limits_authoritative`.
    pub gate: String,
    /// Whether it passed.
    pub passed: bool,
    /// Why, in operator language. Always populated, pass or fail.
    pub detail: String,
    /// `true` for gates that stand in for a missing hardware safety function.
    pub safety_relevant: bool,
}

/// Summary of a parsed job.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct JobSummary {
    /// Placement rows in the file.
    pub tasks: usize,
    /// Of which enabled.
    pub enabled: usize,
    /// Positioned feeder slots.
    pub feeder_slots: usize,
    /// Of which loaded.
    pub feeders_loaded: usize,
    /// Panel copies.
    pub panel_copies: usize,
    /// Enabled placements × panel copies.
    pub total_placements: usize,
    /// Every cross-check defect, rendered.
    pub defects: Vec<String>,
    /// How many secret fields the scrubber redacted from the trailer. Non-zero on the
    /// real files — proof the scrubber fired.
    pub redactions: usize,
}

/// Summary of a motion plan.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct PlanSummary {
    /// Fetch strategy used.
    pub strategy: String,
    /// Placements that produced a cycle.
    pub placed: usize,
    /// Program duration, seconds.
    pub duration_s: f64,
    /// Ops in the program.
    pub ops: usize,
    /// Ops flagged safety-relevant (valve commands, descents into the work).
    pub safety_relevant_ops: usize,
    /// Checkpoints sampled.
    pub checkpoints: usize,
    /// Feeder changes under the chosen strategy vs naive file order.
    pub feeder_changes: usize,
    /// Naive file-order feeder changes, for comparison.
    pub feeder_changes_file_order: usize,
    /// Whether the plan is fit to drive the real machine.
    pub production_ready: bool,
    /// Every plan defect, rendered.
    pub defects: Vec<String>,
}

/// Summary of the migration → freeze readiness check.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ReadinessSummary {
    /// Whether a production profile could be frozen now. Currently always `false`.
    pub ready: bool,
    /// Every blocker, rendered, so the path to production is visible at once.
    pub blockers: Vec<String>,
}

/// Summary of a simulated supervisory run over a loopback link.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct DryRunSummary {
    /// Supervisory cycles executed.
    pub cycles: u64,
    /// Machine state reached at the end, rendered.
    pub final_state: String,
    /// Whether the supervisor issued a stop at any point.
    pub stop_issued: bool,
    /// Link proof at the end, rendered.
    pub link: String,
    /// The operator command outcomes observed, in order.
    pub command_log: Vec<String>,
    /// What was on the other end: a loopback with no hardware, or a real controller.
    ///
    /// ⚠ This exists because the header used to say "loopback link, no hardware" for
    /// `udp-run` too, which talks to a live board. A report that mislabels a live run as
    /// hardware-free is the kind of thing somebody trusts at the machine.
    #[serde(default)]
    pub link_kind: String,
}

/// The whole report.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct RunReport {
    /// Which subcommand produced it.
    pub command: String,
    /// The safety residuals active on this machine, rendered. Never empty.
    pub safety_residuals: Vec<String>,
    /// Production gates and their verdicts.
    pub gates: Vec<GateVerdict>,
    /// Present when a job was parsed.
    pub job: Option<JobSummary>,
    /// Present when a plan was built.
    pub plan: Option<PlanSummary>,
    /// Present when readiness was evaluated.
    pub readiness: Option<ReadinessSummary>,
    /// Present when a dry run was executed.
    pub dry_run: Option<DryRunSummary>,
    /// Present when `zmc-dry-run` executed the gantry path against a simulated `ZMC`.
    #[serde(default)]
    pub zmc_dry_run: Option<crate::zmc_run::ZmcDryRunSummary>,
    /// Present when `zmc-probe` read a controller — or could not reach one.
    #[serde(default)]
    pub zmc_probe: Option<crate::zmc_probe::ZmcProbeSummary>,
    /// `mvs-probe`'s result: the cameras this host can see. Read-only.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub mvs_probe: Option<crate::mvs_probe::MvsProbeSummary>,
    /// Whether a real run would be permitted right now.
    pub real_run_permitted: bool,
}

impl RunReport {
    /// Every gate passed.
    #[must_use]
    pub fn all_gates_pass(&self) -> bool {
        self.gates.iter().all(|g| g.passed)
    }

    /// Serialise as pretty JSON.
    ///
    /// # Errors
    /// Only if serialisation itself fails, which for this plain data does not happen.
    pub fn to_json(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string_pretty(self)
    }

    /// Render for a terminal.
    #[must_use]
    pub fn render_text(&self) -> String {
        let mut out = String::new();
        let mut line = |s: String| {
            out.push_str(&s);
            out.push('\n');
        };
        line(format!("== smt {} ==", self.command));

        line("\n⚠ SAFETY RESIDUALS (this machine, as built)".to_owned());
        for r in &self.safety_residuals {
            line(format!("  ⚠ {r}"));
        }

        if let Some(j) = &self.job {
            line("\nJOB".to_owned());
            line(format!(
                "  {} placements ({} enabled) × {} panel copies = {} physical placements",
                j.tasks, j.enabled, j.panel_copies, j.total_placements
            ));
            line(format!("  {} feeder slots, {} loaded", j.feeder_slots, j.feeders_loaded));
            line(format!("  trailer secrets redacted: {}", j.redactions));
            if j.defects.is_empty() {
                line("  cross-check: clean".to_owned());
            } else {
                line(format!("  cross-check: {} defect(s)", j.defects.len()));
                for d in &j.defects {
                    line(format!("    - {d}"));
                }
            }
        }

        if let Some(p) = &self.plan {
            line("\nPLAN".to_owned());
            line(format!("  strategy: {}", p.strategy));
            line(format!(
                "  {} placed, {:.2} s, {} ops ({} safety-relevant), {} checkpoints",
                p.placed, p.duration_s, p.ops, p.safety_relevant_ops, p.checkpoints
            ));
            line(format!(
                "  feeder changes: {} (file order would be {})",
                p.feeder_changes, p.feeder_changes_file_order
            ));
            line(format!("  production-ready: {}", if p.production_ready { "yes" } else { "NO" }));
            for d in &p.defects {
                line(format!("    - {d}"));
            }
        }

        if let Some(r) = &self.readiness {
            line("\nPROFILE READINESS".to_owned());
            if r.ready {
                line("  READY".to_owned());
            } else {
                line(format!("  NOT READY ({} blocker(s))", r.blockers.len()));
                for b in &r.blockers {
                    line(format!("    - {b}"));
                }
            }
        }

        if let Some(d) = &self.dry_run {
            let kind = if d.link_kind.is_empty() {
                "loopback link, no hardware".to_owned()
            } else {
                d.link_kind.clone()
            };
            line(format!("\nSUPERVISOR RUN ({kind})"));
            line(format!("  {} cycles, final state {}", d.cycles, d.final_state));
            line(format!("  stop issued: {}", d.stop_issued));
            line(format!("  link: {}", d.link));
            for c in &d.command_log {
                line(format!("    {c}"));
            }
        }

        if let Some(p) = &self.zmc_probe {
            line("\nZMC PROBE (read-only — every command below is a query)".to_owned());
            line(format!("  controller: {}", p.address));
            if !p.linked {
                line(format!(
                    "  ⛔ not linked: {}",
                    p.link_error.as_deref().unwrap_or("no reason given")
                ));
            } else {
                line(format!(
                    "  version: {}",
                    p.version.as_deref().unwrap_or("⚠ no reply to ?*VERSION")
                ));
                line(format!(
                    "  {} queries, {} failed",
                    p.transcript.len(),
                    p.transcript.iter().filter(|l| !l.ok).count()
                ));
                for l in &p.transcript {
                    line(format!(
                        "    {:<18} {} {}",
                        l.sent,
                        if l.ok { "->" } else { "!!" },
                        l.got
                    ));
                }
            }
            for e in &p.errors {
                line(format!("  ⚠ {e}"));
            }
            for n in &p.notes {
                line(format!("  {n}"));
            }
        }

        if let Some(m) = &self.mvs_probe {
            line("\nCAMERA PROBE (read-only — nothing is opened and no frame is taken)".to_owned());
            line(format!("  MVS SDK: {}", m.sdk_version));
            if !m.enumerated {
                line(format!(
                    "  ⛔ not enumerated: {}",
                    m.failure.as_deref().unwrap_or("no reason given")
                ));
            } else if m.cameras.is_empty() {
                line("  no camera found".to_owned());
            } else {
                for c in &m.cameras {
                    let mut l = format!("  [{}] {} {}", c.index, c.transport, c.model);
                    if !c.serial.is_empty() {
                        l.push_str(&format!(" serial {}", c.serial));
                    }
                    if let Some(ip) = &c.ip {
                        l.push_str(&format!(" at {ip}"));
                    }
                    if !c.user_defined_name.is_empty() {
                        l.push_str(&format!(" (\"{}\")", c.user_defined_name));
                    }
                    if c.tunes_packet_size {
                        l.push_str(" [GigE: packet size tuned at open]");
                    }
                    match &c.bound_to {
                        Some(pane) => l.push_str(&format!(" -> {pane}")),
                        // ⚠ Named, not inferred. Enumeration order is not an identity.
                        None => l.push_str(" -> ⚠ not bound to a pane"),
                    }
                    line(l);
                }
            }
            for n in &m.next_steps {
                line(format!("  ⚠ {n}"));
            }
        }

        if let Some(z) = &self.zmc_dry_run {
            line("\nZMC GANTRY DRY RUN (simulated controller — nothing moved)".to_owned());
            line(format!(
                "  {} of {} X/Y moves accepted, {} commands ({} motive)",
                z.moves_accepted, z.moves_requested, z.commands, z.motive_commands
            ));
            line(format!("  scale: {}", z.scale));
            line(format!("  commanded motion: {:.3} s", z.commanded_motion_s));
            line(format!("  throughput: {}", z.predicted_throughput));
            for t in &z.axis_types {
                line(format!("  {t}"));
            }
            line(format!("  ⚠ travel limits: {}", z.limit_inputs));
            line(format!("  ⚠ racking: {}", z.racking));
            if z.limit_refusals > 0 {
                line(format!(
                    "  ⚠ {} move(s) refused by a soft limit — the envelope and the written \
                     limits disagree",
                    z.limit_refusals
                ));
            }
            if z.live_permitted {
                line("  LIVE MOTION: every precondition met".to_owned());
            } else {
                line(format!("  LIVE MOTION REFUSED ({} precondition(s))", z.live_refusals.len()));
                for r in &z.live_refusals {
                    line(format!("    - {r}"));
                }
            }
            for e in &z.errors {
                line(format!("    ! {e}"));
            }
            if !z.transcript_head.is_empty() {
                line(format!(
                    "  transcript (first {} of {} commands; --json for all):",
                    z.transcript_head.len(),
                    z.transcript.len()
                ));
                for t in &z.transcript_head {
                    line(format!("    {t}"));
                }
            }
        }

        if !self.gates.is_empty() {
            line("\nPRODUCTION GATES".to_owned());
            for g in &self.gates {
                let mark = if g.passed { "PASS" } else { "FAIL" };
                let flag = if g.safety_relevant { " ⚠" } else { "" };
                line(format!("  [{mark}] {}{flag}: {}", g.gate, g.detail));
            }
            line(format!(
                "\nREAL RUN PERMITTED: {}",
                if self.real_run_permitted { "yes" } else { "NO" }
            ));
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_round_trips() {
        let mut r = RunReport { command: "plan".into(), ..Default::default() };
        r.safety_residuals.push("Single-channel safety wiring".into());
        r.gates.push(GateVerdict {
            gate: "limits_authoritative".into(),
            passed: false,
            detail: "placeholder limits".into(),
            safety_relevant: true,
        });
        let json = r.to_json().expect("serialises");
        let back: RunReport = serde_json::from_str(&json).expect("deserialises");
        assert_eq!(back, r);
        assert!(!back.all_gates_pass());
    }

    #[test]
    fn text_render_always_shows_residuals_and_gate_verdicts() {
        let mut r = RunReport { command: "run".into(), ..Default::default() };
        r.safety_residuals.push("Single-channel safety wiring".into());
        r.gates.push(GateVerdict {
            gate: "residuals_acknowledged".into(),
            passed: false,
            detail: "nobody has acknowledged".into(),
            safety_relevant: true,
        });
        let text = r.render_text();
        assert!(text.contains("⚠ Single-channel safety wiring"));
        assert!(text.contains("[FAIL] residuals_acknowledged ⚠"));
        assert!(text.contains("REAL RUN PERMITTED: NO"));
    }
}
