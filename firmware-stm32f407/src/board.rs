//! `Board` — the real `Hardware` implementation for the STM32F407ZET6.
//!
//! # ⚠ This file has not been compiled or run on hardware
//!
//! It is written against the RM0090 register layout (via the PAC) and stm32f4xx-hal, but
//! nobody has flashed it. Treat it as a correct-shaped starting point, not a finished
//! driver: compile it on your toolchain, fill in [`crate::board_config`] from your
//! schematic, and bring it up one peripheral at a time. On a machine with no hardware
//! E-stop, verify the drive-enable and limit wiring *first*.
//!
//! The simple, safety-relevant paths (drive disable, limits, valves, ticks, host UART,
//! vacuum ADC) are implemented against stable registers. The two timer-heavy,
//! board-specific pieces — step generation and encoder feedback — are marked stubs with
//! sketches, because they depend on which timers and pins your board uses and cannot be
//! guessed.

use crate::board_config::{axis_pins, drive_enable, VACUUM_ADC_CHANNEL, VALVE_PINS};
use crate::gpio::{configure_input, configure_output, read_pin, write_pin};
use crate::safety::disable_drives_hard;
use smt_firmware::hal::{axis_index, Axis, Hardware, LimitState, Valve, AXES};
use stm32f4xx_hal::pac;

/// Owns the peripherals the control core drives. Constructed once in `init`.
pub struct Board {
    /// Latest commanded step target per axis. A step-generation ISR (see
    /// `command_axis_steps`) consumes these; stored here so the ISR and the control loop
    /// share one source of truth.
    targets: [i32; AXES],
}

impl Board {
    /// Initialise the peripherals and return the board.
    ///
    /// Order is deliberate: the drive-enable port's clock is enabled and the line driven
    /// to DISABLED *first*, so that from the earliest possible moment a fault (including a
    /// panic) can cut the drives. Everything else follows.
    ///
    /// This runs on the post-reset HSI clock (16 MHz). Configure the PLL for 168 MHz here
    /// for real performance — left out so there is no untested clock-tree code between
    /// you and a first blink.
    ///
    /// # Safety
    /// Takes exclusive ownership of the device peripherals; call exactly once from
    /// `main`.
    pub unsafe fn init() -> Self {
        let rcc = &*pac::RCC::ptr();
        // Enable clocks for every GPIO port this firmware touches, plus USART2 and ADC1.
        // (Enabling all of GPIOA..GPIOE is cheap and avoids a per-pin lookup here.)
        rcc.ahb1enr().modify(|_, w| {
            w.gpioaen().set_bit().gpioben().set_bit().gpiocen().set_bit();
            w.gpioden().set_bit().gpioeen().set_bit()
        });
        rcc.apb1enr().modify(|_, w| w.usart2en().set_bit());
        rcc.apb2enr().modify(|_, w| w.adc1en().set_bit());

        // Drive-enable pin: output, immediately disabled. Do this before anything else.
        configure_output(drive_enable::PORT, drive_enable::PIN);
        disable_drives_hard();

        // Valve outputs, de-energised.
        for (port, pin) in VALVE_PINS {
            configure_output(port, pin);
            write_pin(port, pin, false);
        }

        // Limit inputs (floating; add pull-ups here if the switches need them).
        for (port, pin) in axis_pins::LIMIT {
            configure_input(port, pin);
        }

        // Host UART and vacuum ADC: see the marked helpers; both need pin/AF details
        // filled in for your board before they read/write real data.
        configure_host_uart();
        configure_vacuum_adc();

        Board { targets: [0; AXES] }
    }
}

impl Hardware for Board {
    fn now_ticks(&self) -> u64 {
        // DWT cycle counter: enabled in `main` before the loop. Free, monotonic, wraps
        // at 2^32 core cycles (~25 s at 168 MHz) — the control core only ever takes
        // differences over intervals far shorter than that, so the low 32 bits suffice.
        // A 64-bit tick would need a wrap-extending overflow counter; add one if any
        // interval can exceed the wrap period.
        u64::from(cortex_m::peripheral::DWT::cycle_count())
    }

    fn read_host(&mut self, buf: &mut [u8]) -> usize {
        // Poll USART2 RX: read while the RXNE flag is set. Non-blocking.
        let mut n = 0;
        // SAFETY: single-reader access to USART2 data/status registers from the loop.
        unsafe {
            let uart = &*pac::USART2::ptr();
            for slot in buf.iter_mut() {
                if uart.sr().read().rxne().bit_is_clear() {
                    break;
                }
                *slot = uart.dr().read().dr().bits() as u8;
                n += 1;
            }
        }
        n
    }

    fn write_host(&mut self, bytes: &[u8]) -> usize {
        // Poll USART2 TX: write when TXE is set. Blocks per byte until the shift register
        // is free, which at 115200 is sub-100 µs — acceptable for the small status
        // frames the firmware sends. A DMA path is the upgrade if TX volume grows.
        // SAFETY: single-writer access to USART2 from the loop.
        unsafe {
            let uart = &*pac::USART2::ptr();
            for &b in bytes {
                while uart.sr().read().txe().bit_is_clear() {}
                uart.dr().write(|w| w.dr().bits(u16::from(b)));
            }
        }
        bytes.len()
    }

    fn command_axis_steps(&mut self, axis: Axis, target_steps: i32) {
        // Record the target. STEP GENERATION IS NOT IMPLEMENTED HERE: on the real board a
        // TIM1/TIM8 (advanced-timer) ISR should ramp step pulses toward `targets[axis]`
        // with acceleration limiting, updating a DIR pin from the sign of the remaining
        // distance. That ISR reads `targets` and drives the step outputs; wiring it is
        // the main on-board task and depends on your timer/pin assignment.
        self.targets[axis_index(axis)] = target_steps;
    }

    fn axis_feedback(&self, axis: Axis) -> Option<i32> {
        // ENCODER FEEDBACK IS NOT IMPLEMENTED HERE. For a closed-loop axis, configure a
        // timer in encoder mode and return its counter as steps. For an OPEN-LOOP axis
        // (possibly R — the unresolved hardware question) return `None`: the firmware
        // must not receive a fabricated position, and `None` correctly disables
        // following-error detection for that axis.
        let _ = axis;
        None
    }

    fn read_limit(&self, axis: Axis) -> LimitState {
        let (port, pin) = axis_pins::LIMIT[axis_index(axis)];
        // SAFETY: raw IDR read, no side effects. Adjust the active level to your switches
        // (here: a HIGH reads as triggered).
        let triggered = read_pin(port, pin);
        if triggered {
            LimitState::Triggered
        } else {
            LimitState::Clear
        }
    }

    fn read_vacuum_adc(&self) -> u16 {
        // Single conversion on ADC1, channel VACUUM_ADC_CHANNEL. `configure_vacuum_adc`
        // set the channel up; here we start a conversion and read the result.
        // SAFETY: single-reader access to ADC1 from the loop.
        unsafe {
            let adc = &*pac::ADC1::ptr();
            adc.cr2().modify(|_, w| w.swstart().set_bit());
            while adc.sr().read().eoc().bit_is_clear() {}
            adc.dr().read().data().bits()
        }
    }

    fn set_valve(&mut self, valve: Valve, energised: bool) {
        let i = match valve {
            Valve::VacuumPick => 0,
            Valve::PurgeBlow => 1,
        };
        let (port, pin) = VALVE_PINS[i];
        write_pin(port, pin, energised);
    }

    fn disable_drives(&mut self) {
        // The same raw path the panic handler uses. Also de-energise the valves so a
        // stop does not leave vacuum or purge on.
        disable_drives_hard();
        for (port, pin) in VALVE_PINS {
            write_pin(port, pin, false);
        }
        // STEP GENERATION HALT: on the real board, also stop the step timers here so no
        // further pulses are emitted regardless of `targets`.
    }
}

/// Configure USART2 for the host link. **Stub — fill in AF pin setup and the exact BRR
/// for your clock.** With HSI at 16 MHz, BRR = 16_000_000 / 115200 ≈ 139 (0x8B).
///
/// # Safety
/// Raw USART/GPIO configuration; clocks must be enabled first.
unsafe fn configure_host_uart() {
    let uart = &*pac::USART2::ptr();
    // PA2 (TX) / PA3 (RX) as AF7 must be set up in GPIOA AFRL/MODER here first.
    // Baud from 16 MHz HSI: mantissa/fraction packed in BRR.
    uart.brr().write(|w| w.bits(139));
    uart.cr1().modify(|_, w| w.ue().set_bit().te().set_bit().re().set_bit());
    let _ = crate::board_config::HOST_UART_BAUD;
}

/// Configure ADC1 for a single-channel vacuum read. **Stub — set the channel's sample
/// time and the pin's analog mode for your board.**
///
/// # Safety
/// Raw ADC configuration; the ADC clock must be enabled first.
unsafe fn configure_vacuum_adc() {
    let adc = &*pac::ADC1::ptr();
    adc.cr2().modify(|_, w| w.adon().set_bit());
    // Set the regular sequence to the one vacuum channel.
    adc.sqr3().modify(|_, w| w.sq1().bits(VACUUM_ADC_CHANNEL & 0x1F));
}
