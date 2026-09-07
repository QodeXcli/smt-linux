//! `Board` — the real `Hardware` implementation for the STM32F407ZET6.
//!
//! # ⚠ It compiles for the target; it has never run on hardware
//!
//! Written against the RM0090 register layout (via the PAC) and stm32f4xx-hal, and it
//! builds clean for `thumbv7em-none-eabihf`. Nobody has flashed it. Treat it as a
//! correct-shaped starting point, not a finished driver: fill in [`crate::board_config`]
//! from your schematic and bring it up one peripheral at a time, with the **drives
//! mechanically disconnected**, verifying the drive-enable and limit wiring first.
//!
//! The simple, safety-relevant paths (drive disable, limits, valves, ticks, host UART,
//! vacuum switch) are implemented against stable registers. The two timer-heavy,
//! board-specific pieces — step generation and encoder feedback — are marked stubs with
//! sketches, because they depend on which timers and pins your board uses and cannot be
//! guessed. **The machine cannot move under this firmware**: `command_axis_targets`
//! records a target and emits no pulses.

use core::sync::atomic::{AtomicU32, Ordering};

use crate::board_config::{
    axis_pins, drive_enable, host_uart_pins, VALVE_ACTIVE_HIGH_ENERGISES, VALVE_PINS,
};
use crate::gpio::{
    configure_alternate, configure_input, configure_output, read_pin, write_pin, Pull,
};
use crate::safety::disable_drives_hard;
use smt_firmware::hal::{axis_index, Axis, Hardware, LimitState, Valve, AXES};
use stm32f4xx_hal::pac;

/// High half of the extended 64-bit tick, incremented whenever the DWT cycle counter is
/// seen to wrap. See [`Board::now_ticks`].
static TICK_HIGH: AtomicU32 = AtomicU32::new(0);
/// The last raw DWT value observed, used to detect the wrap.
static TICK_LAST: AtomicU32 = AtomicU32::new(0);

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
    /// Order is deliberate: **every** GPIO port clock is enabled first, then the
    /// drive-enable line is configured as an output and driven to DISABLED, so that from
    /// the earliest possible moment a fault (including a panic) can cut the drives.
    /// Everything else follows.
    ///
    /// ⚠ The clocks come before the drive-enable write and not after, and all ports are
    /// enabled rather than the ones we think we use, because a GPIO write to a port whose
    /// clock is off **silently does nothing**. That would make `disable_drives_hard()` —
    /// this firmware's entire stop path — a no-op, including in the panic handler.
    /// Enabling all nine costs a handful of µA and removes the failure mode.
    ///
    /// This runs on the post-reset HSI clock (16 MHz). Configure the PLL for 168 MHz here
    /// for real performance — left out so there is no untested clock-tree code between
    /// you and a first blink. If you do, re-derive
    /// [`crate::axis_config::WATCHDOG_DEADLINE_TICKS`], which is in core cycles.
    ///
    /// # Safety
    /// Takes exclusive ownership of the device peripherals; call exactly once from
    /// `main`.
    pub unsafe fn init() -> Self {
        let rcc = &*pac::RCC::ptr();
        // ⚠ Clock every GPIO port A..I before touching any pin. See the note above.
        rcc.ahb1enr().modify(|_, w| {
            w.gpioaen().set_bit().gpioben().set_bit().gpiocen().set_bit();
            w.gpioden().set_bit().gpioeen().set_bit().gpiofen().set_bit();
            w.gpiogen().set_bit().gpiohen().set_bit().gpioien().set_bit()
        });
        rcc.apb1enr().modify(|_, w| w.usart2en().set_bit());

        // Drive-enable pin: output, immediately disabled. Do this before anything else.
        configure_output(drive_enable::PORT, drive_enable::PIN);
        disable_drives_hard();

        // Valve outputs, de-energised. `set_valve` owns the polarity; go through it so
        // the rest level cannot drift from the polarity constant.
        for (port, pin) in VALVE_PINS {
            configure_output(port, pin);
            write_pin(port, pin, !VALVE_ACTIVE_HIGH_ENERGISES);
        }

        // Limit inputs. ⚠ Pulled to the *inactive* level, so a disconnected input reads
        // as not-triggered rather than as noise. That is not fail-safe against a severed
        // limit wire — nothing here is; it is fail-*defined*, which is the most an input
        // with no supervision can give. Do not swap it for a pull to the active level:
        // that turns every unpopulated axis into a permanent stop.
        let limit_pull = if axis_pins::LIMIT_ACTIVE_LOW { Pull::Up } else { Pull::Down };
        for (port, pin) in axis_pins::LIMIT {
            configure_input(port, pin, limit_pull);
        }

        // The vacuum sensor is a digital switch (SMC ZSE30A), not an ADC input. Its NPN
        // open-collector output only pulls LOW, so it needs a pull-up to read HIGH when
        // idle. ⚠ The internal ~40 kΩ works on the bench; prefer an external 4.7-10 kΩ
        // to 3.3 V next to the servo drives. Never pull up to the sensor's 24 V rail.
        let vac_pull = if axis_pins::VACUUM_ACTIVE_LOW { Pull::Up } else { Pull::Down };
        configure_input(axis_pins::VACUUM_SWITCH.0, axis_pins::VACUUM_SWITCH.1, vac_pull);

        configure_host_uart();

        Board { targets: [0; AXES] }
    }
}

impl Hardware for Board {
    /// Monotonic tick, in core cycles, extended to a true 64 bits.
    ///
    /// # ⚠ Safety-relevant: the naive version disarms the watchdog
    ///
    /// The DWT cycle counter is **32-bit** and wraps every 2^32 core cycles — 268 s at
    /// the 16 MHz HSI, 25.6 s at 168 MHz. Returning it zero-extended looks harmless but
    /// is not, because every consumer in `smt-firmware` computes elapsed time with
    /// `saturating_sub`:
    ///
    /// * `Watchdog::silent_for` becomes `now.saturating_sub(last)` = **0** for a whole
    ///   wrap period after each wrap, so the host-silence watchdog — the firmware's one
    ///   automatic stop when the link dies — stops tripping.
    /// * `Trajectory::setpoint` sees `now <= first.at_tick` and returns the **first**
    ///   checkpoint's position, commanding the gantry back to where it was.
    ///
    /// So the counter is extended here with a high half bumped on each observed wrap.
    /// This requires being called **more often than once per wrap period**, which the
    /// free-running control loop is by a wide margin; it is only a concern if the loop is
    /// ever paced slower than ~25 s, which would be broken for other reasons.
    ///
    /// The update is done inside `interrupt::free` so that a future ISR calling this
    /// cannot interleave between the load and the store and lose a wrap.
    fn now_ticks(&self) -> u64 {
        cortex_m::interrupt::free(|_| {
            let raw = cortex_m::peripheral::DWT::cycle_count();
            let last = TICK_LAST.load(Ordering::Relaxed);
            let mut high = TICK_HIGH.load(Ordering::Relaxed);
            if raw < last {
                high = high.wrapping_add(1);
                TICK_HIGH.store(high, Ordering::Relaxed);
            }
            TICK_LAST.store(raw, Ordering::Relaxed);
            (u64::from(high) << 32) | u64::from(raw)
        })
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

    /// Read one axis's limit switch.
    ///
    /// # ⚠ Safety-relevant — polarity here decides whether the axis stops or digs in
    ///
    /// This used to hard-code "HIGH means triggered", which is **backwards** for this
    /// machine: the disassembled legacy firmware reads its limit and home inputs
    /// active-LOW at the pin (`docs/FIRMWARE-FINDINGS.md`, Finding 5). With the inverted
    /// sense the firmware reads *clear* at exactly the moment the axis reaches its end
    /// stop and keeps driving into it. The polarity is now
    /// [`axis_pins::LIMIT_ACTIVE_LOW`], defaulting to the legacy behaviour, and must be
    /// confirmed at the MCU pin — an optocoupler in the path inverts it again.
    fn read_limit(&self, axis: Axis) -> LimitState {
        let (port, pin) = axis_pins::LIMIT[axis_index(axis)];
        let level = read_pin(port, pin);
        let triggered = if axis_pins::LIMIT_ACTIVE_LOW { !level } else { level };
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
        // PIN NOT ASSIGNED YET — fill in from the schematic worksheet. The pull-up is
        // configured in `init` from the same polarity constant used here, so the two
        // cannot drift apart.
        let (port, pin) = axis_pins::VACUUM_SWITCH;
        let level = read_pin(port, pin);
        if axis_pins::VACUUM_ACTIVE_LOW {
            !level
        } else {
            level
        }
    }

    fn set_valve(&mut self, valve: Valve, energised: bool) {
        let i = match valve {
            Valve::VacuumPick => 0,
            Valve::PurgeBlow => 1,
        };
        let (port, pin) = VALVE_PINS[i];
        // ⚠ Opto-isolated relay boards are usually *sinking*: a LOW energises the relay.
        // Getting this backwards energises both valves the moment the pins are
        // configured. `init` uses the same constant for the rest level.
        write_pin(port, pin, energised == VALVE_ACTIVE_HIGH_ENERGISES);
    }

    /// # ⚠ Safety-relevant — this is the firmware's entire automatic stop
    ///
    /// The machine's E-stop is the only stop that survives this MCU failing, and it needs
    /// a person (`docs/SAFETY-RESIDUALS.md`). Note also what the E-stop does *not* do,
    /// and why the valves are handled here: cutting drive power does not vent a valve, so
    /// a stop that left vacuum or purge energised would leave a part held or air blowing.
    fn disable_drives(&mut self) {
        // The same raw path the panic handler uses.
        disable_drives_hard();
        for (port, pin) in VALVE_PINS {
            write_pin(port, pin, !VALVE_ACTIVE_HIGH_ENERGISES);
        }
        // STEP GENERATION HALT: on the real board, also stop the step timers here so no
        // further pulses are emitted regardless of `targets`. Nothing emits pulses today,
        // so there is nothing to halt — this comment becomes a defect the moment the step
        // ISR exists.
    }
}

/// Configure USART2 for the host link.
///
/// # ⚠ This is very likely the wrong peripheral entirely
///
/// The disassembled legacy firmware shows the PC link is **UDP over Ethernet** (board
/// `192.168.1.116`), not a UART (`docs/FIRMWARE-FINDINGS.md`). This USART path is kept
/// only so the serial-modelled link layer builds; on the real board it will receive
/// nothing, the watchdog will trip on host silence, and the firmware will sit in
/// `LocalStop` with the drives disabled. That is the correct failure, but it means a
/// flash of this firmware **cannot talk to the host and cannot move the machine** — see
/// `docs/CAPTURE-GUIDE.md` for what has to be captured before the Ethernet path exists.
///
/// The AF pin setup — previously a comment saying it "must be set up here first", with no
/// code — is now actually done, so this function no longer silently configures a UART
/// whose pins are still plain inputs.
///
/// BRR is computed for the post-reset 16 MHz HSI with OVER8=0: `16_000_000 / 115200 ≈
/// 139`. ⚠ Re-derive it if you configure the PLL; USART2 is on APB1, whose clock is
/// PCLK1, not the core clock.
///
/// # Safety
/// Raw USART/GPIO configuration; clocks must be enabled first.
unsafe fn configure_host_uart() {
    configure_alternate(host_uart_pins::TX.0, host_uart_pins::TX.1, host_uart_pins::AF);
    configure_alternate(host_uart_pins::RX.0, host_uart_pins::RX.1, host_uart_pins::AF);

    let uart = &*pac::USART2::ptr();
    const PCLK1_AT_RESET_HZ: u32 = 16_000_000;
    let brr = PCLK1_AT_RESET_HZ / crate::board_config::HOST_UART_BAUD;
    uart.brr().write(|w| w.bits(brr));
    uart.cr1().modify(|_, w| w.ue().set_bit().te().set_bit().re().set_bit());
}
