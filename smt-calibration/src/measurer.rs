//! The seams the teach routines need from the machine: camera measurements,
//! feeder advance, vacuum readings, tip checks, valve control.
//!
//! Each trait is one question the host answers. The host implementations live
//! in `smt-app` (cameras via `smt-vision-ffi`, motion via the router, vacuum
//! via the link's switch reading); the HIL tests use in-memory fakes. An
//! `Err` is always an honest refusal with an operator-facing message — a
//! teach that cannot measure refuses rather than recording a guess.

use smt_link::udp::{HeadValve, ValveSignal};

/// Measures a feeder's pick point in machine millimetres.
///
/// The caller moves the gantry to the nominal position first; the measurer
/// images it (top camera) and returns the measured machine XY of the pick
/// point — the centre of the part in the pocket, or of the pocket itself.
/// A successful measurement also proves a part is present at the pick point,
/// which is how the teach routines check a pocket after advancing the tape.
pub trait PositionMeasurer {
    /// Measure the pick point for `feeder` with the gantry at
    /// (`gantry_x_mm`, `gantry_y_mm)`. Returns the measured machine XY.
    ///
    /// # Errors
    /// Anything that prevents a measurement: no part visible, camera error,
    /// uncalibrated scale. The message is the operator-facing refusal.
    fn measure_pick_point(
        &mut self,
        feeder: u8,
        gantry_x_mm: f64,
        gantry_y_mm: f64,
    ) -> Result<(f64, f64), String>;
}

/// Advances one feeder tape by one part.
///
/// The host implementation sends the pneumatic advance sequence
/// (`"01<n>k"` → sleep interval → `"01<n>q"` to `:1000`) via the router.
/// Electric feeders refuse honestly: their advance sequence is unknown
/// (`12<m>` family interleaved, counter initial value unknown), so an
/// electric feeder cannot be taught until its sequence is decoded.
pub trait FeederAdvancer {
    /// Advance feeder `feeder` by one part.
    ///
    /// # Errors
    /// The feeder kind is unknown or electric, the advance sequence failed,
    /// or the link failed. The message is the operator-facing refusal.
    fn advance(&mut self, feeder: u8) -> Result<(), String>;
}

/// Reads the shared vacuum switch for a pick verification.
///
/// The host implementation feeds this from the firmware's vacuum-switch
/// reading over the link. Until that path is decoded, the teach routines run
/// on the bottom-camera tip check alone — see [`crate::pick_depth`].
pub trait VacuumProbe {
    /// `true` when the switch asserts vacuum for `head` right now.
    ///
    /// # Errors
    /// No vacuum reading is available (link path not decoded, sensor
    /// offline). The message is the operator-facing refusal.
    fn vacuum_asserted(&mut self, head: u8) -> Result<bool, String>;
}

/// Checks whether a part is gripped on a nozzle tip (bottom camera).
///
/// The host implementation parks the nozzle over the bottom camera and runs
/// the subpixel chip align on the tip region: found with a good score means
/// a part is on the tip.
pub trait TipChecker {
    /// `true` when a part is on the tip of `head` right now.
    ///
    /// # Errors
    /// Anything that prevents the check: camera error, nozzle not over the
    /// camera, uncalibrated scale. The message is the operator-facing refusal.
    fn part_on_tip(&mut self, head: u8) -> Result<bool, String>;
}

/// Opens or closes one head valve (vacuum or blow-off) for one nozzle.
///
/// The host implementation sends the valve datagram to the head board
/// (`:2000`) via the router. The vacuum signal is a level: it stays open
/// until closed, so the pick-depth teach closes it on every exit path — the
/// tests assert that sequence, because a valve left open is a part dropped
/// somewhere over the board.
pub trait ValveControl {
    /// Set one valve to a signal (`OPEN` / `CLOSED`).
    ///
    /// # Errors
    /// The link failed. The message is the operator-facing refusal.
    fn set_valve(&mut self, valve: HeadValve, signal: ValveSignal) -> Result<(), String>;
}
