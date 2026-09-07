# Firmware — STM32F407 (`smt-firmware`)

The on-MCU control core. Rust, `no_std`, no allocation. **All logic is host-testable**
because every hardware touch goes through the `hal::Hardware` trait; the crate has 30+
tests that run on the host against a mock, with no board.

## Architecture (per `CLAUDE.md`)

The axis loop lives on the MCU and runs as fast as the MCU can. The host cannot command
motion every tick — at 115200 baud a command/response pair costs over a millisecond — so
it **streams trajectory checkpoints ahead of time** and the firmware interpolates between
them locally (`trajectory.rs`, the Grbl/LinuxCNC pattern). The link is a *refill* rate,
not a servo rate.

| Module | Responsibility |
|---|---|
| `hal.rs` | The `Hardware` trait (timers, step generators, encoders, limits, ADC, valves, `disable_drives`) + a host mock |
| `trajectory.rs` | Fixed-capacity checkpoint ring, linear interpolation, **underrun = hold + stop, never extrapolate** |
| `watchdog.rs` | Independent local stop when the host goes silent |
| `axis.rs` | Soft limits + following-error, honest `FollowingUnknown` for an open-loop axis |
| `proto.rs` | The new host↔firmware command payloads (little-endian, ours to define) |
| `lib.rs` | `Firmware::control_tick()` — the loop that composes it all |

## ⚠ Safety

The firmware stops on: host silence (watchdog), any axis fault, a trajectory underrun, an
unexpected limit switch, or a host STOP. **Every one of those runs on this same MCU** — if
the MCU itself hangs, none fire. The machine's hardware E-stop does cut drive power
independent of this chip (installed 2026-09-07), and it is the only stop that survives a
hung MCU — but it needs a person to press it, so it is not a substitute for any of the
above. `Hardware::disable_drives` must be made as close to hardware as the board allows
(de-assert the drive-enable line and halt the step timers directly), and the panic handler
on-target must call it.

A local stop is **latched** (Axiom A3): frames resuming does not clear it; only an
authorised `try_rearm` returns the firmware to `Idle` — never straight to motion.

## The new protocol vs. the legacy one

Both firmware and host are rewritten in Rust, so the host↔firmware protocol is **ours to
define** — `proto.rs` gives explicit little-endian payloads with no ambiguity. It reuses
the legacy frame *envelope* and codec (`smt-protocol`, same `0xAA55 … 0x0D0A` framing) so
one capture tool and one decoder serve both the legacy machine during migration and the
new firmware in service. The legacy payload-layout unknowns are a migration concern for
the *old* firmware, orthogonal to this.

## The on-target shell — `firmware-stm32f407/` (compiles; not yet flashed)

The bare-metal entry point now exists as the `firmware-stm32f407` crate, **excluded from
the host workspace** so it builds only for the board. It compiles clean for
`thumbv7em-none-eabihf` (≈8 KB release), but has not been run on hardware. See
`firmware-stm32f407/README.md`. It provides: `main.rs` (`#[entry]` + a panic handler that
cuts drives), `board.rs` (the `Hardware` impl over RM0090 registers), `safety.rs` (the
raw drive cut usable from the panic handler), and `board_config.rs` (the pins to fill in
from the schematic). Two peripherals — step generation and encoder feedback — are marked
stubs, since they depend on the board's timer/pin assignment.

### Build details

This crate is pure logic; the bare-metal entry point is a thin shell kept out of the
workspace so everything builds and tests on the host with no embedded toolchain. On the
target you add:

- `cortex-m-rt` with `#[entry]`, and a `memory.x` for the STM32F407ZET6 (1 MB flash / 192
  KB RAM).
- A panic handler that calls `disable_drives` before halting — a panic must not leave the
  drives live.
- `struct Board;` implementing `hal::Hardware` over the device HAL (TIM1/TIM8 step PWM,
  encoder timers, GPIO limits, ADC vacuum, relay valves, a free-running tick timer).

```rust,ignore
#[entry]
fn main() -> ! {
    let board = Board::init();
    let mut fw = Firmware::<Board, 32>::new(board, AXIS_CONFIGS, WATCHDOG_TICKS, CHECKSUM);
    loop { fw.control_tick(); }
}
```

The `32` is the trajectory depth; size it from the RAM budget and the host's refill
latency.
