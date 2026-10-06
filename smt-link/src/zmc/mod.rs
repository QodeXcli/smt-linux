//! # The third link: motion on the `ZMC304X-1`
//!
//! `CLAUDE.md` records the owner's 2026-09-26 decision that **X / Y1 / Y2 move to the
//! `ZMC304X-1`**, while the vendor gantry board keeps the feeders, the conveyor and its
//! clamp, the vacuum pump and the rail width, and the head board keeps the lifts,
//! rotations and valves. That makes **three controllers on three links**, and this module
//! is the third one's host side.
//!
//! | module | speaks | state |
//! |---|---|---|
//! | [`zbasic`] | ZBasic command strings — the grammar [`ZmcConsole`] carries | **rendered and tested**; every string is printable before anything is sent |
//! | [`scale`] | mm ↔ command pulses, and the Delta `P1-44`/`P1-45` gear behind it | typed, and **refuses to call an unmeasured scale authoritative** |
//! | [`sim`] | a four-axis `ZMC` in memory, with trapezoidal timing | the **dry-run** backend, and the default |
//! | [`gantry`] | X with Y1/Y2 as a pair: configure, home, move, stop | complete against [`ZmcConsole`]; live motion is gated |
//!
//! ## Why the FFI binding is not in *this* crate
//!
//! ✓ **2026-10-05: it exists now, in `smt-zmc-ffi`.** The owner supplied `zmotion.h` and a
//! 64-bit `zmotion.dll` (`4.8.6.64`), which is the "or the headers" half of the rule
//! quoted below, so the binding was written — four `extern` declarations, each carrying
//! its header line number. It is a crate of its own because the workspace sets
//! `unsafe_code = "forbid"` and that stays true of every crate but one. This crate still
//! depends on no hardware library and still builds and tests on any host.
//!
//!
//! The documented path to a `ZMC` is `libzmotion.so` / `zmotion.dll` and
//! `ZMC_DirectCommand`, which takes a ZBasic command string over the network and returns
//! the controller's reply (`docs/MOTION-CONTROLLER-SELECTION.md` §14). The SDK is
//! downloaded and a local session has already read this controller with it — firmware
//! `4.4000`, `ATYPE` `7 7 7 7`, `UNITS 1`.
//!
//! That document also sets a rule this module keeps: **"Do not reconstruct signatures
//! from `nm`. The headers, or nothing."** A C symbol carries no type information, and
//! guessing an out-parameter on the library that commands three servo drives is the class
//! of mistake this project refuses elsewhere. So [`ZmcConsole`] is a trait with one
//! method, the real backend is a dozen-line impl written against the vendor headers **on
//! the target host**, and nothing in this workspace needs a hardware library to build or
//! test. It is the same shape `transport::ByteTransport` already uses for the serial port.
//!
//! ## ✓ The grammar, checked against Zmotion's own documentation — 2026-10-05
//!
//! This module was written against the `ZMC` **hardware** manual's examples, with the
//! ZBasic **software** manual not in hand. On 2026-10-05 the four readings that mattered
//! were checked against Zmotion's published documentation, and all four held:
//!
//! | reading | status |
//! |---|---|
//! | `ATYPE = 7` is a pulse+direction axis | ✓ **and more**: `7` is pulse+direction **with the `EZ` index input**. See [`zbasic::AxisType`] |
//! | `CANCEL(2)` / `RAPIDSTOP(2)` stop current **and** buffered motion | ✓ and both verbs share four modes; `RAPIDSTOP` applies to every axis. See [`zbasic::StopMode`] |
//! | `IDLE` is non-zero when motion has ended | ✓ `0` while moving, `-1` when done |
//! | `DATUM(mode)` homes **one** axis, so a gantry needs one call per axis | ✓ and it zeroes that axis's `DPOS` |
//!
//! ✓✓ The `ATYPE` answer closes `docs/HARDWARE-FINDINGS.md` §15.6, which recorded the
//! value as *"reported as read, not as understood"*, and §15.7's conditional with it: the
//! `EZ` input is exactly what the precise switch-then-index homing modes need, so **this
//! machine's as-found axis type is the one that permits them** ([`zbasic::DatumMode`]).
//!
//! ⚠ **Provenance, stated precisely.** The table came from Zmotion's own published
//! documentation reached through search, **not** from the manual PDF in this repository —
//! the vendor's site is unreachable from this environment, so nothing was quoted from a
//! file anyone here can open. That is better than a gloss and weaker than a citation.
//! [`zbasic::ZmcCommand::render`] stays public and total for exactly that reason: every
//! byte this module would send can be printed and diffed against `ZDevelop`'s own
//! terminal **before** a controller sees it. See `docs/zmc-motion.md`.
//!
//! ## ⚠⚠ Safety — this is a motion path, so the residuals are restated
//!
//! Single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person** — nothing stops this machine automatically except
//! software that may itself have failed (`docs/SAFETY-RESIDUALS.md`). Specific to this
//! link:
//!
//! * **Racking is undetected today.** The Delta's `OA`/`OB`/`OZ` into the `ZMC`'s
//!   `EA±`/`EB±`/`EZ±` is what would make a `Y1` vs `Y2` comparison possible
//!   (`docs/HARDWARE-FINDINGS.md` §11.2). Nothing is wired and no threshold is chosen, so
//!   [`gantry::RackingWatch::NotFitted`] is what this module reports — "cannot see",
//!   never "sees nothing".
//! * **Travel limits are unenforced at both ends.** `P2-15`/`P2-16`/`P2-17` are `0` on
//!   the drive under test, and the `ZMC`'s soft limits read `±200,000,000`, which is off
//!   in practice. [`gantry::Gantry::configure`] writes real soft limits **and** the
//!   `FWD_IN` / `REV_IN` switch inputs that are the only thing making the controller
//!   enforce a limit from a switch at all. ⚠⚠ It cannot wire a switch that is not wired:
//!   with [`gantry::LimitInputs::NotWired`] it writes no input rather than pointing one at
//!   an input that carries nothing, because a configured-looking limit that enforces
//!   nothing is worse than an unset one.
//! * **`AXIS_ENABLE` read `1` on all four axes.** If pin 3 is wired to the drives' `SON`,
//!   the drives are energised now. That is a hazard this module can describe and not one
//!   it can remove.
//! * **A stop must reach three controllers over three links.** This module stops the
//!   axes it owns; fanning a stop out to all three is `crate::stop`, which exists because
//!   `CLAUDE.md` names the gap: nothing modelled "a stop was accepted by two of three".

/// The ZBasic command grammar: typed commands rendered to the strings a console sends.
pub mod zbasic;

/// mm ↔ command pulses, and the Delta electronic gear that decides the ratio.
pub mod scale;

/// A four-axis `ZMC` in memory: the dry-run backend, with trapezoidal move timing.
pub mod sim;

/// The gantry: X, and Y1/Y2 as a commanded pair.
pub mod gantry;

pub use gantry::{Gantry, GantryError, HomingConfig, LimitInputs, MotionMode};
pub use scale::{DeltaGear, PulseScale, ScaleSource};
pub use sim::SimulatedZmc;
pub use zbasic::{AxisType, DatumMode, StopMode, ZmcAxis, ZmcCommand, ZmcConsole, ZmcConsoleError};
