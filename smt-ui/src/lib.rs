//! # smt-ui — the operator console
//!
//! A console the operator opens in a browser on the machine PC: two camera panes, the
//! controls grouped by subsystem with an explanation beside each one, and the
//! pick-and-place program with what is still missing before it can run.
//!
//! | module | holds |
//! |---|---|
//! | [`http`] | a small HTTP/1.1 server on `std::net` — no web framework, no system libraries |
//! | [`state`] | what the page shows, as data; the front end renders this and nothing else |
//! | [`camera_feed`] | the frame-source seam, and the honest stand-in while the MVS SDK is not bound |
//! | [`server`] | the routes, and [`ConsoleBackend`], the seam the application fills |
//! | [`assets`] | the page, embedded in the binary |
//!
//! ## Where this sits
//!
//! Below `smt-app` (Axiom A8): this crate knows how to render and route and nothing about
//! jobs, planners or links. Every decision about whether an action may run belongs to the
//! backend the application implements.
//!
//! ## ⚠⚠ Safety — a console that can command a machine
//!
//! Single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person**. `SafetyResidual::AS_BUILT` is unchanged by this crate.
//! The console renders those residuals in its footer on every page, and they are not
//! collapsible.
//!
//! Three properties this crate holds to:
//!
//! - ⚠ **It binds to loopback.** [`http::ServerConfig::LOOPBACK`] is reachable from the
//!   machine PC and from nowhere else. There is no authentication in this crate, so a
//!   routable bind would put the machine's controls on the factory network.
//! - ⚠ **A disabled button is a courtesy, never a guard.** Anything the page renders as
//!   blocked is refused again by [`ConsoleBackend::act`] if it is posted anyway.
//! - ⚠ **A pane that is not live says why, in words.** It never shows a blank image or a
//!   frozen last frame: an operator who cannot tell "no camera" from "a dark field" has
//!   been told something false.

pub mod assets;
pub mod camera_feed;
pub mod http;
pub mod server;
pub mod state;

pub use camera_feed::{CameraStatus, FrameSource, NoCamera};
pub use http::ServerConfig;
pub use server::{serve, ConsoleBackend};
pub use state::{
    ActionOutcome, Availability, CameraPane, ConsoleState, Control, ControlGroup, NextStep,
    ProgramView,
};
