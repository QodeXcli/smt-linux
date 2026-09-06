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

## ⚠ Safety

There is no hardware E-stop on this machine. Bring the firmware up with the **drives
mechanically disconnected** until the drive-enable and limit wiring is verified. The
panic handler and every local stop cut motor power through a raw register write
(`src/safety.rs`) so a fault stops the gantry — but that is still software on this MCU
and cannot save a hung core. A hardware E-stop that cuts drive power independent of this
chip remains the standing recommendation.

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
