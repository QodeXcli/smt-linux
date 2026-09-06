//! Bare-metal entry point for the STM32F407ZET6.
//!
//! # ⚠ Not yet compiled or flashed
//!
//! This shell is written against RM0090 / stm32f4xx-hal but has never been built on the
//! target or run on hardware — the host workspace has no embedded toolchain, so it is
//! excluded from it. Build it from this directory (`cargo build --release`) on a machine
//! with the `thumbv7em-none-eabihf` target and flash with `cargo run` (probe-rs). Fill in
//! [`board_config`] from your schematic first, and bring the machine up with the drives
//! mechanically disconnected until the drive-enable and limit wiring is verified — there
//! is no hardware E-stop.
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
/// needed, works from here). This is the firmware's last act, and on a machine with no
/// hardware E-stop it is the difference between a stopped gantry and a runaway one after
/// a firmware fault. It cannot help if the core itself has locked up — only a hardware
/// E-stop can — which is exactly why that remains the standing recommendation.
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    safety::disable_drives_hard();
    // Halt. A production build might instead reset via SCB::sys_reset() after logging,
    // but only once the reset path is known not to re-energise the drives on the way up.
    loop {
        cortex_m::asm::nop();
    }
}
