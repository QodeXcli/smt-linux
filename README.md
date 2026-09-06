# smt-linux — SMT pick-and-place platform

A software rewrite for an existing, working SMT pick-and-place machine: STM32F407
controller, proprietary binary protocol over RS-232, four axes (X/Y/Z/R), pneumatic
pick, Hikvision + Halcon vision. Rust throughout, firmware and host.

> ## ⚠ This machine has no hardware E-stop
>
> Every stop this software can produce is software-mediated and does not happen if the
> host, the link, or the firmware has failed. See **[docs/SAFETY-RESIDUALS.md](docs/SAFETY-RESIDUALS.md)**
> before touching any code path that commands motion.

## Where to start

| Document | What it is |
|---|---|
| [`CLAUDE.md`](CLAUDE.md) | Project brief and the hardware decisions that are settled |
| [`docs/ARCH-SMT-3.1.md`](docs/ARCH-SMT-3.1.md) | Architecture baseline — read for the axioms, not the EtherCAT specifics |
| [`docs/legacy-system-report.md`](docs/legacy-system-report.md) | Reverse-engineered documentation of the current working machine |
| [`docs/SAFETY-RESIDUALS.md`](docs/SAFETY-RESIDUALS.md) | The safety gaps this machine has, and what closes them |
| [`docs/MIGRATION-PLAN.md`](docs/MIGRATION-PLAN.md) | Moving the legacy tuned calibration into typed parameters |
| [`docs/PHASE0-CONTRACT-REPORT.md`](docs/PHASE0-CONTRACT-REPORT.md) | What the contract layer contains and what is still open |

## Layout

```
smt-contract/     Phase 0 contracts: types, proofs, policies. No I/O.
docs/             Architecture, legacy machine, safety, migration.
```

`smt-contract` sits at the bottom of the dependency graph (Axiom A8). Runtime, motion,
perception, transport, safety, fault and evidence crates will depend inward on it; UI
and supervisor depend outward. Cycles are architecture defects.

## Build

```sh
cargo build
cargo test           # 137 tests
cargo clippy --all-targets
cargo doc --open     # the module docs are the real reference
```

Requires a stable Rust toolchain (1.75+). No external system dependencies at this stage —
the contract crate deliberately has none.

## Current status

Phase 0. The contract layer is complete and tested; no firmware or host binaries exist
yet, by design — see `CLAUDE.md` item 3 and the "what should happen next" section of the
Phase 0 report.
