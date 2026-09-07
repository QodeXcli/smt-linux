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

use crate::board_config::{axis_pins, drive_enable, VALVE_PINS};
use crate::gpio::{configure_input, configure_output, read_pin, write_pin};
use crate::safety::disable_drives_hard;
use smt_firmware::hal::{axis_index, Axis, Hardware, LimitState, Valve, AXES};
use stm32f4xx_hal::pac;

/// Owns the peripherals the control core drives. Constructed once in `init`.
pub struct Board {
    /// Latest commanded step target vector, written by the control loop and consumed by
    /// the master-ticker step-generation ISR.
    ///
    /// # ⚠ Not yet safe to share with an ISR
    /// Today nothing else touches this: there is no step ISR, so there is no race. The
    /// moment one exists, a plain `[i32; AXES]` shared between the ISR and the control
    /// loop is a **data race and undefined behaviour**. Before wiring the ISR this must
    /// become either RTIC-managed resources (compile-time-checked sharing, the preferred
    /// route) or explicit atomics / a critical section. This comment is the reminder.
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
        // The vacuum sensor is a digital switch (SMC ZSE30A), so it needs a GPIO
        // input, not the ADC. Configured alongside the limit inputs below.
        configure_input(axis_pins::VACUUM_SWITCH.0, axis_pins::VACUUM_SWITCH.1);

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

    fn command_axis_targets(&mut self, targets: [i32; AXES]) {
        // Record the whole target vector. STEP PULSE OUTPUT IS NOT WIRED HERE YET.
        //
        // The generation *algorithm* is done and host-tested: `smt_firmware::stepgen`
        // implements the coordinated Bresenham master-ticker loop. What remains is
        // board-specific and needs the schematic:
        //   1. a fixed-rate timer (e.g. TIM6/TIM7, a simple basic timer) raising an
        //      interrupt at F_tick, which calls `StepGen::tick(self.targets)`;
        //   2. writing the resulting per-axis step/dir onto the real pins via `BSRR`.
        //
        // Deliberately NOT one PWM timer per axis: independent timers drift out of
        // phase and leave the commanded straight line. Also note only TIM1/TIM8 carry a
        // repetition counter on this part, far too few for four axes.
        self.targets = targets;
    }

    fn axis_feedback(&self, axis: Axis) -> Option<i32> {
        // ENCODER FEEDBACK IS NOT IMPLEMENTED HERE. For a closed-loop axis, configure a
        // timer in hardware encoder mode (never an interrupt per edge) and return its
        // counter as steps.
        //
        // Timer budget on this part: only TIM2 and TIM5 are 32-bit, so at most two axes
        // get an overflow-free counter. A 16-bit counter (TIM3/TIM4) needs its update
        // interrupt to extend the count in software — cheap, since it fires once per
        // 65536 counts, not per edge, but it must not be forgotten.
        //
        // For an OPEN-LOOP axis (possibly R — the unresolved hardware question) return
        // `None`: the firmware must not receive a fabricated position, and `None`
        // correctly disables following-error detection for that axis.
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

    fn read_vacuum_switch(&self) -> bool {
        // The fitted sensor is an SMC ZSE30A-01-N-L: a DIGITAL vacuum switch. No ADC is
        // involved — the legacy controller never read its ADC at all, and the setpoint
        // and hysteresis are configured on the sensor's own display, not here.
        //
        // ⚠ WIRING — get this wrong and you destroy the pin or invert the logic:
        //
        //   * The output is **NPN open-collector**: it SINKS when asserted. So the line
        //     is pulled LOW for "vacuum present" and floats otherwise. It therefore
        //     needs a pull-up, and this function inverts to return plain `true` =
        //     vacuum present.
        //   * **Pull up to 3.3 V only.** The sensor is powered from 24 V; pulling its
        //     output up to 24 V and feeding that to a GPIO destroys the pin — the
        //     STM32F407 is 5 V-tolerant on some pins, never 24 V. If isolation is wanted
        //     (and the machine already opto-isolates its limit inputs), put an
        //     optocoupler in the path — then re-confirm the polarity at the pin, because
        //     an opto stage can invert it again.
        //   * The internal pull-up (~40 kΩ) works on the bench; prefer an external
        //     4.7–10 kΩ to 3.3 V for noise immunity next to the servo drives.
        //
        // PIN NOT ASSIGNED YET — fill in from the schematic worksheet, then read it the
        // same way `read_limit` reads its inputs.
        let (port, pin) = axis_pins::VACUUM_SWITCH;
        // Active-low at the pin: 0 = vacuum present.
        !read_pin(port, pin)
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


