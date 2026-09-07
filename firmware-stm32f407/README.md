# firmware-stm32f407 — bare-metal shell

The on-target entry point for the STM32F407ZET6. It wires the host-tested
`smt-firmware` control core to real silicon. **This crate builds for the board, not the
host**, so it is excluded from the workspace; build it from this directory.

## Status

Compiles for `thumbv7em-none-eabihf` (debug and release), clean under clippy. Release
footprint ≈ 8 KB flash. **It has not been flashed or run on hardware** — nobody has a
board here. Treat it as a verified-to-compile starting point, and bring it up carefully.

## Before you flash

1. Fill in `src/board_config.rs` from your schematic: the drive-enable pin (the single
   most safety-critical constant), limit-switch pins, valve relay pins, the vacuum ADC
   channel, and the host UART pins.
2. Two peripherals are deliberately left as marked stubs because they depend on your
   timer/pin assignment and cannot be guessed:
   - **step generation** in `Board::command_axis_steps` (a TIM1/TIM8 ISR ramping pulses
     toward the target with acceleration limiting);
   - **encoder feedback** in `Board::axis_feedback` (a timer in encoder mode; return
     `None` for a genuinely open-loop axis — do not fabricate a position).
3. `Board::init` runs on the post-reset HSI clock (16 MHz). Configure the PLL for 168 MHz
   for real performance, and re-derive `WATCHDOG_DEADLINE_TICKS` and the UART `BRR`.

## ⚠ Read `docs/FLASH-READINESS.md` before flashing

Short version: **not yet.** This crate builds clean for the target, and six real defects
were found and fixed on 2026-09-07 (a wrapping 32-bit tick that disarmed the watchdog,
GPIO helpers that silently ignored ports F–I, clocks enabled for only half the ports,
inverted limit polarity, missing input pull-ups, a UART configured onto unconfigured
pins). But the machine still **cannot move** under this firmware (no step ISR) and
**cannot talk to the host** (the link is UDP, not USART), and flashing erases the only
working controller you have. `docs/commissioning-gates.md` gate 3 — a *proven* flash
restore — blocks this.

## ⚠ Safety

Bring the firmware up with the **drives mechanically disconnected** until the
drive-enable and limit wiring is verified. The panic handler and every local stop cut
motor power through a raw register write (`src/safety.rs`) so a fault stops the gantry —
but that is still software on this MCU and cannot save a hung core.

The machine's hardware E-stop can: it cuts drive power independent of this chip
(installed and confirmed 2026-09-07, `docs/SAFETY-RESIDUALS.md`). It needs a person to
press it, so it is not a substitute for anything above — it is what covers the case where
everything above has failed.

## Build and flash

```sh
# From this directory (firmware-stm32f407/):
rustup target add thumbv7em-none-eabihf
cargo build --release
cargo run --release          # flashes via probe-rs (edit runner in .cargo/config.toml)
```

The layout: `main.rs` (entry + panic handler), `board.rs` (`Hardware` impl), `gpio.rs`
(raw GPIO helpers), `safety.rs` (the hard drive cut), `board_config.rs` (the pins to
fill in), `axis_config.rs` (soft limits — placeholders until the frozen profile supplies
step-per-mm), `memory.x` (linker), `build.rs` (places `memory.x`).
