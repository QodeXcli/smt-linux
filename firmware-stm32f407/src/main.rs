//! Bare-metal entry point for the STM32F407ZET6.
//!
//! # ⚠ Builds for the target; never flashed. Read this before you flash it.
//!
//! Written against RM0090 / stm32f4xx-hal. It **compiles clean** for
//! `thumbv7em-none-eabihf` (this crate is excluded from the host workspace, so build it
//! from this directory: `cargo build --release`, flash with `cargo run` via probe-rs).
//! Compiling is not working. What this firmware does on the real board today:
//!
//! * **It cannot move the machine.** `Board::command_axis_targets` records a target and
//!   emits no step pulses; there is no step ISR yet.
//! * **It cannot talk to the host.** The link here is USART2, and the legacy machine's
//!   PC link is UDP over Ethernet (`docs/FIRMWARE-FINDINGS.md`).
//! * So it will boot, see no host frame, trip the watchdog after
//!   [`axis_config::WATCHDOG_DEADLINE_TICKS`], and hold the drives disabled. That is the
//!   intended failure and it is safe — but it means flashing gains no function yet.
//!
//! Two things must happen before flashing, neither of them software:
//!
//! 1. **Read out and verify a restore of the existing firmware.** The vendor controller
//!    is the only working one; flashing over it without a proven restore path is
//!    irreversible (`docs/commissioning-gates.md`, gate 3).
//! 2. **Fill in [`board_config`] from the schematic**, then verify the drive-enable and
//!    limit wiring with a meter, drives mechanically disconnected.
//!
//! The loop is intentionally trivial: all behaviour lives in the host-tested
//! `smt-firmware` control core, and this file only wires it to silicon.

#![no_std]
#![no_main]

mod axis_config;
mod board;
mod board_config;
mod gpio;
mod safety;

use core::panic::PanicInfo;
use cortex_m_rt::entry;
use smt_firmware::Firmware;
use smt_protocol::checksum::{ChecksumAlgorithm, ChecksumSpan, ChecksumStrategy};

/// Trajectory buffer depth. 32 checkpoints is a few hundred milliseconds of lookahead at
/// typical refill rates; size it from your RAM budget and host refill latency.
const TRAJECTORY_DEPTH: usize = 32;

/// The frame checksum for the new host↔firmware protocol. Ours to choose (unlike the
/// legacy protocol's unknown one); the host must use the identical strategy.
fn checksum() -> ChecksumStrategy {
    ChecksumStrategy::new(ChecksumAlgorithm::Xor, ChecksumSpan::CommandThroughPayload)
}

#[entry]
fn main() -> ! {
    // Enable the DWT cycle counter as the monotonic tick source before anything reads it.
    let mut core = cortex_m::Peripherals::take().expect("core peripherals available once");
    core.DCB.enable_trace();
    core.DWT.enable_cycle_counter();

    // SAFETY: called exactly once; takes ownership of the device peripherals. `init`
    // drives the drive-enable line to DISABLED before returning.
    let board = unsafe { board::Board::init() };

    let mut fw = Firmware::<board::Board, TRAJECTORY_DEPTH>::new(
        board,
        axis_config::axis_configs(),
        axis_config::WATCHDOG_DEADLINE_TICKS,
        checksum(),
    );

    // The control loop. Every decision — motion, and every stop — is made inside
    // control_tick(); this loop only calls it as fast as the core allows.
    loop {
        let _report = fw.control_tick();
        // A real build may sleep-until-interrupt here (WFI) if the tick is timer-paced,
        // or spin if it is free-running. Left as a tight spin for the skeleton.
    }
}

/// Panic handler.
///
/// # ⚠ Safety-relevant — a panic must not leave the drives live
///
/// Before halting, cut motor power through the raw register path (no owned peripherals
/// needed, works from here). This is the firmware's last act, and it is the difference
/// between a stopped gantry and a runaway one after a firmware fault. It cannot help if
/// the core itself has locked up; only the machine's hardware E-stop can, and only once
/// someone presses it (`docs/SAFETY-RESIDUALS.md`).
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    safety::disable_drives_hard();
    // Halt. A production build might instead reset via SCB::sys_reset() after logging,
    // but only once the reset path is known not to re-energise the drives on the way up.
    loop {
        cortex_m::asm::nop();
    }
}
