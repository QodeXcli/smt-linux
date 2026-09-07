//! The hard, register-level drive cut.
//!
//! # ⚠ This is the firmware's entire stop path
//!
//! When the firmware must stop — a panic, a watchdog trip, any local stop — it drives the
//! drive-enable line to its disabled level through a **raw register write**, taking no
//! owned peripheral and allocating nothing, so it works from inside the panic handler
//! where the normal HAL objects are gone.
//!
//! It is still software on this MCU and cannot save a hung core. The machine's hardware
//! E-stop can — it cuts motor power upstream of this chip
//! (`smt_contract::safety_state`, `docs/SAFETY-RESIDUALS.md`) — but it needs a person to
//! press it. So this function is the strongest *automatic* guarantee available, and the
//! button is the strongest guarantee full stop. They are not substitutes for each other:
//! this one runs when nobody is watching, that one runs when this chip has stopped
//! running anything.
//!
//! # Preconditions, and why they are now enforced
//!
//! A GPIO write to a port whose clock is disabled, or to a port letter the helpers do not
//! handle, **silently does nothing** — and this is the one function in the firmware where
//! that is unacceptable. Both holes are closed:
//!
//! * `Board::init` enables the clocks for *all* GPIO ports A..I before configuring any
//!   pin, so the drive-enable port is clocked whatever the schematic turns out to say.
//! * `board_config` carries a `const` assertion that `drive_enable::PORT` is a port
//!   `crate::gpio` actually drives, so an unsupported letter is a build error.
//!
//! One precondition remains and cannot be enforced in software: **the pin and polarity
//! must match the board.** Verify with a meter, with the drives mechanically
//! disconnected, before the first powered bring-up.

use crate::board_config::drive_enable;
use crate::gpio::write_pin;

/// Drive the drive-enable line to its DISABLED level. Safe to call from anywhere,
/// including the panic handler.
///
/// ⚠ Between reset and `Board::init` the GPIO clocks are off, so a panic in that window
/// (for example the `Peripherals::take()` in `main`) cannot cut the drives. That window
/// is a few dozen instructions long and ends before anything is commanded to move; the
/// drives are also still in their power-on state, not enabled by this firmware. It is
/// noted rather than fixed because fixing it means enabling clocks before the panic
/// handler could possibly need them, which `Board::init` already does as its first act.
pub fn disable_drives_hard() {
    // Disabled level is LOW when a HIGH enables the drives, and HIGH otherwise.
    let disabled_level_high = !drive_enable::ACTIVE_HIGH_ENABLES;
    write_pin(drive_enable::PORT, drive_enable::PIN, disabled_level_high);
}
