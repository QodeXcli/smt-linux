//! What the console shows, as data.
//!
//! The front end renders this and nothing else: there is no second source of truth in the
//! JavaScript, and no label that the Rust side cannot account for. Every control carries
//! its own [`Control::why`] — the user's requirement that an operator can see, beside each
//! thing they may change, what it is for — and every control that is unavailable carries
//! [`Control::blocked`], the reason, in the same words the report uses.

use serde::{Deserialize, Serialize};

/// A camera pane.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CameraPane {
    /// Stable id, used in the stream URL.
    pub id: String,
    /// What the operator calls it.
    pub title: String,
    /// What this camera is for, in one line.
    pub why: String,
    /// `true` when real frames are arriving.
    pub live: bool,
    /// Why not, when not live. Shown in the pane instead of an image.
    pub unavailable: Option<String>,
    /// Pixel size, when known.
    pub size: Option<(u32, u32)>,
}

/// How available a control is.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Availability {
    /// The operator may use it now.
    Ready,
    /// It exists and is refused, with the reason.
    Blocked {
        /// Why, in operator language.
        reason: String,
    },
    /// It is not implemented on this machine yet, with what is missing.
    NotBuilt {
        /// What has to exist first.
        missing: String,
    },
}

impl Availability {
    /// Whether the front end should enable the button.
    #[must_use]
    pub const fn is_ready(&self) -> bool {
        matches!(self, Availability::Ready)
    }
}

/// One thing the operator can do.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Control {
    /// The action id posted back to `/api/action`.
    pub action: String,
    /// The button's label.
    pub title: String,
    /// **What it is for** — shown beside the control, always, not on hover.
    pub why: String,
    /// Whether it can be used, and why not.
    pub state: Availability,
    /// ⚠ What this does physically, for anything that moves or energises something.
    /// `None` for a control that only reads.
    pub moves_something: Option<String>,
}

/// A group of controls — one subsystem, one box on the page.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ControlGroup {
    /// The box's heading.
    pub title: String,
    /// What this subsystem is, in one line.
    pub why: String,
    /// Which controller owns it, as the operator would need to know it.
    pub controller: String,
    /// The controls.
    pub controls: Vec<Control>,
}

/// A step in "what to do next", ordered, with the first unfinished one first.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NextStep {
    /// What to do.
    pub step: String,
    /// Why it has to happen before the machine can place a part.
    pub why: String,
    /// `true` once it is satisfied.
    pub done: bool,
    /// `true` when only a person at the machine can do it.
    pub needs_a_person: bool,
}

/// The pick-and-place program's state.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ProgramView {
    /// The job file in use.
    pub job_file: String,
    /// Placement rows in the file.
    pub tasks: usize,
    /// Of which enabled.
    pub enabled: usize,
    /// Enabled placements × panel copies.
    pub total_placements: usize,
    /// Loaded feeders.
    pub feeders_loaded: usize,
    /// Cross-check defects, rendered.
    pub defects: Vec<String>,
    /// Placements the planner could place.
    pub placed: usize,
    /// Commanded X/Y motion time for the whole plan, seconds, from the dry run.
    pub commanded_motion_s: Option<f64>,
    /// Components per hour, with its basis named — never a bare number.
    pub throughput: Option<String>,
    /// Whether a real run would be permitted right now.
    pub production_ready: bool,
}

/// Everything the page renders.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ConsoleState {
    /// One line naming what the machine is doing, or not doing.
    pub headline: String,
    /// The two camera panes.
    pub cameras: Vec<CameraPane>,
    /// The control groups, in the order they are shown.
    pub groups: Vec<ControlGroup>,
    /// The program.
    pub program: ProgramView,
    /// The ordered list of what has to happen next.
    pub next_steps: Vec<NextStep>,
    /// ⚠ The standing safety residuals, verbatim. Always rendered, never collapsed.
    pub residuals: Vec<String>,
    /// The last action's outcome, for the banner.
    pub last_action: Option<ActionOutcome>,
}

/// What came of an action the operator pressed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActionOutcome {
    /// The action that ran.
    pub action: String,
    /// Whether it did what it said.
    pub ok: bool,
    /// One line for the banner.
    pub summary: String,
    /// The detail, as lines — a command transcript, a refusal list, a stop's fan-out.
    pub detail: Vec<String>,
}

impl ActionOutcome {
    /// A successful outcome.
    #[must_use]
    pub fn ok(action: &str, summary: impl Into<String>) -> Self {
        ActionOutcome {
            action: action.to_string(),
            ok: true,
            summary: summary.into(),
            detail: Vec::new(),
        }
    }

    /// A refusal. ⚠ A refused action is reported as a refusal, never as a quiet no-op.
    #[must_use]
    pub fn refused(action: &str, summary: impl Into<String>) -> Self {
        ActionOutcome {
            action: action.to_string(),
            ok: false,
            summary: summary.into(),
            detail: Vec::new(),
        }
    }

    /// Attach detail lines.
    #[must_use]
    pub fn with_detail(mut self, lines: impl IntoIterator<Item = String>) -> Self {
        self.detail = lines.into_iter().collect();
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_blocked_control_is_not_ready_and_carries_its_reason() {
        let c = Control {
            action: "zmc.move".into(),
            title: "حرکت گانتری".into(),
            why: "گانتری را به مختصات داده‌شده می‌برد".into(),
            state: Availability::Blocked {
                reason: "مقیاس پالس بر میلی‌متر اندازه‌گیری نشده".into()
            },
            moves_something: Some("محورهای X و Y را حرکت می‌دهد".into()),
        };
        assert!(!c.state.is_ready());
        let json = serde_json::to_string(&c).expect("serialises");
        assert!(json.contains("اندازه‌گیری نشده"), "the reason must reach the page: {json}");
    }

    #[test]
    fn a_refusal_is_not_reported_as_success() {
        let o = ActionOutcome::refused("zmc.move", "گانتری هوم نشده است");
        assert!(!o.ok);
    }

    #[test]
    fn the_state_round_trips_through_json() {
        let s = ConsoleState {
            headline: "آماده نیست".into(),
            residuals: vec!["E-stop دست آدم می‌خواهد".into()],
            ..ConsoleState::default()
        };
        let json = serde_json::to_string(&s).expect("serialises");
        let back: ConsoleState = serde_json::from_str(&json).expect("deserialises");
        assert_eq!(back, s);
    }
}
