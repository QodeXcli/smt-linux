//! # smt-app
//!
//! The host application: the one process that composes every layer beneath it —
//! migration, job, planner, supervisor, link — into a command line. It sits at the top
//! of the one-way dependency graph (Axiom A8) and is depended on by nothing.
//!
//! ## What it will and will not do today
//!
//! It **will** parse the real board program, build and simulate a motion plan, evaluate
//! profile-freeze readiness, and drive the supervisor over a loopback link end to end.
//! It **will not** move the machine: [`gates`] enumerates the production gates, and a
//! real run is refused until every one passes. Today every gate correctly fails, and the
//! app's most important output is the exact list of why. No serial port is ever opened
//! on a refused run.
//!
//! ## ⚠ Safety — a working E-stop is not a safe machine
//!
//! The machine's E-stop cuts motor power and locks the controller out until it is
//! released. What it is **not** is a safety domain: the wiring is single-channel, there
//! is no EDM, there is no guard interlock, and every stop this software *commands* is
//! still software-mediated. Every report this app prints leads with the standing safety
//! residuals, and the gates that stand in for missing hardware safety functions are
//! marked `safety_relevant`. Nothing here may be read as a stop guarantee.

#![cfg_attr(test, allow(clippy::indexing_slicing))]

pub mod config;
pub mod gates;
pub mod pipeline;
pub mod report;

/// Dual-camera MJPEG service replacing `camera_service.py` (port 8082). Only
/// compiled with `--features mvs-ffi,zmc-ffi` (both vendor SDKs); see the module.
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
pub mod camera_service;

/// Enterprise Admin Teach & Verify API (`/api/admin/*` on port 8082): armed-session
/// motion endpoints for nozzle calibration, feeder teach, board fiducials and
/// trial-place. Only compiled with `--features mvs-ffi,zmc-ffi`, next to the
/// camera service it drives. See `docs/SAFETY-RESIDUALS.md` 2026-11-30 first.
#[cfg(all(feature = "mvs-ffi", feature = "zmc-ffi"))]
pub mod admin_api;

/// Feeder↔nozzle calibration (`smt calibrate`). `diagnose` and `apply` run
/// anywhere; the teach commands need `--features mvs-ffi,zmc-ffi`.
pub mod calibrate;
