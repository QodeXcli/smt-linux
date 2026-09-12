# smt-linux — SMT pick-and-place platform

A software rewrite for an existing, working SMT pick-and-place machine: STM32F407
controller, proprietary binary protocol over RS-232, four axes (X/Y/Z/R), pneumatic
pick, Hikvision + Halcon vision. Rust throughout, firmware and host.

> ## ⚠ The E-stop works. Nothing else stops this machine by itself.
>
> A hardware E-stop is fitted (confirmed 2026-09-07): it cuts motor power and the
> controller stays locked out until it is released. It is single-channel, unmonitored,
> and it needs a person. Every *automatic* stop this software produces is
> software-mediated and does not happen if the host, the link, or the firmware has
> failed. See **[docs/SAFETY-RESIDUALS.md](docs/SAFETY-RESIDUALS.md)** before touching
> any code path that commands motion.

## Where to start

| Document | What it is |
|---|---|
| [`CLAUDE.md`](CLAUDE.md) | Project brief and the hardware decisions that are settled |
| [`docs/ARCH-SMT-3.1.md`](docs/ARCH-SMT-3.1.md) | Architecture baseline — read for the axioms, not the EtherCAT specifics |
| [`docs/legacy-system-report.md`](docs/legacy-system-report.md) | Reverse-engineered documentation of the current working machine |
| [`docs/SAFETY-RESIDUALS.md`](docs/SAFETY-RESIDUALS.md) | The safety gaps this machine has, and what closes them |
| [`docs/MIGRATION-PLAN.md`](docs/MIGRATION-PLAN.md) | Moving the legacy tuned calibration into typed parameters |
| [`docs/PHASE0-CONTRACT-REPORT.md`](docs/PHASE0-CONTRACT-REPORT.md) | What the contract layer contains and what is still open |
| [`docs/CAPTURE-GUIDE.md`](docs/CAPTURE-GUIDE.md) | Recovering the protocol from live traffic |
| [`docs/VENDOR-REQUEST.md`](docs/VENDOR-REQUEST.md) | **What to ask the manufacturer for** — most of what blocks a production run is a number somebody already wrote down |

## Layout

```
smt-contract/     Phase 0 contracts: types, proofs, policies. No I/O.
smt-protocol/     Framed binary envelope for the NEW host<->firmware protocol. no_std. (Legacy-link analysis behind `legacy`.)
smt-migration/    Parsers for the legacy parameter files -> typed smt-contract values.
smt-link/         Host side of the wire: live UDP/ASCII link to the vendor firmware + framed link for the new firmware -> LinkProof.
smt-firmware/     STM32F407 control core: trajectory streaming, watchdog, axis control. no_std.
smt-supervisor/   Supervisory loop: composes contract, faults, quarantine, state guards, evidence.
smt-vision/       Vision pipeline: camera + Halcon shape matching -> PerceptionProof + correction.
firmware-stm32f407/ Bare-metal on-target shell (excluded from the workspace; builds for the board).
docs/             Architecture, legacy machine, safety, migration, capture.
```

`smt-contract` sits at the bottom of the dependency graph (Axiom A8). Runtime, motion,
perception, transport, safety, fault and evidence crates will depend inward on it; UI
and supervisor depend outward. Cycles are architecture defects.

## Build

```sh
cargo build
cargo test           # 293 tests
cargo clippy --all-targets
cargo doc --open     # the module docs are the real reference
```

Requires a stable Rust toolchain (1.75+). No external system dependencies at this stage —
the contract crate deliberately has none.

## Current status

The full software stack is written and host-tested — contract layer, protocol codec,
calibration migration, serial link, firmware control core, and the supervisory loop that
composes them. The bare-metal on-target shell compiles for the board. What remains before
the machine moves is physical-world work, not code: capturing the legacy serial traffic,
re-measuring calibration to validate it, and filling in the board's pin map.

No firmware and no machine-driving host binaries exist yet, by design. The next step is
not code — it is **capturing the legacy machine's serial traffic before it is replaced**.
Everything the protocol codec deliberately refuses to guess is recoverable from that
capture and from nowhere else. See [`docs/CAPTURE-GUIDE.md`](docs/CAPTURE-GUIDE.md).

```sh
cargo run --example analyse-capture -- capture-host-to-mcu.bin
```
