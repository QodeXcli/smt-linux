//! Per-axis soft limits and following-error thresholds, in steps.
//!
//! **Placeholders.** These come from the migrated calibration and the drive's
//! steps-per-mm, neither of which is wired in yet. The legacy travel limits are X =
//! -660 mm and Y = -430 mm (confirmed in the operating-params file); converting them to
//! step counts needs the steps-per-mm for each drive. Until that is known, these are
//! wide bounds that will not reject a real move — tighten them from the frozen profile
//! before production, because on a machine whose only independent stop is a hand on the E-stop button the soft limit is the
//! only thing between the gantry and its end stop.

use smt_firmware::axis::AxisConfig;
use smt_firmware::hal::Axis;

/// Placeholder axis configuration. Replace from the frozen machine profile.
#[must_use]
pub fn axis_configs() -> [AxisConfig; 4] {
    // Wide provisional bounds in steps. NOT a measurement.
    const WIDE: i32 = 10_000_000;
    let mk = |axis| AxisConfig {
        axis,
        min_steps: -WIDE,
        max_steps: WIDE,
        max_following_error_steps: 2_000,
    };
    [mk(Axis::X), mk(Axis::Y), mk(Axis::Z), mk(Axis::R)]
}

/// Watchdog deadline in DWT ticks. At 16 MHz HSI, 16_000 ticks = 1 ms; a 100 ms host
/// silence deadline is 1_600_000 ticks. Re-derive if you configure the PLL to 168 MHz.
pub const WATCHDOG_DEADLINE_TICKS: u64 = 1_600_000;
