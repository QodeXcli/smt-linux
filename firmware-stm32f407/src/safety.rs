//! The hard, register-level drive cut.
//!
//! # ⚠ This is the closest thing to a hardware stop this machine has
//!
//! There is no hardware E-stop (`smt_contract::safety_state`). When the firmware must
//! stop — a panic, a watchdog trip, any local stop — it drives the drive-enable line to
//! its disabled level through a **raw register write**, taking no owned peripheral and
//! allocating nothing, so it works from inside the panic handler where the normal HAL
//! objects are gone. It is still software on this MCU and cannot save a hung core; it is
//! the strongest guarantee available short of the recommended, still-uninstalled
//! hardware E-stop.

use crate::board_config::drive_enable;
use crate::gpio::write_pin;

/// Drive the drive-enable line to its DISABLED level. Safe to call from anywhere,
/// including the panic handler.
///
/// The port's clock must already be enabled (done in `Board::init`, which enables the
/// drive-enable port's clock before anything else).
pub fn disable_drives_hard() {
    // Disabled level is LOW when a HIGH enables the drives, and HIGH otherwise.
    let disabled_level_high = !drive_enable::ACTIVE_HIGH_ENABLES;
    write_pin(drive_enable::PORT, drive_enable::PIN, disabled_level_high);
}
