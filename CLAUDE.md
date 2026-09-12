# SMT Pick-and-Place Platform — Project Brief

Read this whole file before writing any code. It replaces a long chat history;
treat it as authoritative context, not a suggestion to re-derive from scratch.

## What this project is

A software rewrite for an EXISTING, currently-working SMT pick-and-place machine.
This is not a greenfield robot — it's a real machine with real tuned calibration
data that must be preserved.

### Why we are rewriting at all (owner, 2026-09-07)

**The vendor's original software was full of bugs and genuinely unusable.** The point of
this project is not to reimplement it — it is to reach the **maximum speed and precision
the mechanics can deliver**, on a high-level architecture that makes correctness provable
rather than hoped for.

This has a standing consequence for every decision: **"the legacy machine did X" is
evidence about the hardware, never a target to match.** Where the legacy behaviour is a
limitation rather than a constraint, replace it. Two live examples:

- The legacy firmware generates step pulses by *software toggle inside timer ISRs*,
  rewriting `ARR` on every interrupt (`docs/FIRMWARE-FINDINGS.md`). That is a plausible
  source of the imprecision being complained about, and the coordinated Bresenham
  master-ticker in `smt_firmware::stepgen` already improves on it.
- The link is Ethernet/UDP, not the RS-232 the report claimed, so the "115200 baud caps
  the loop rate" premise in *Adaptations* below is **void**. The achievable host↔MCU rate
  must be measured, and it is likely far higher than the legacy software used.

Preserving the tuned calibration data is still mandatory. Preserving the vendor's
*design* is not. The two source documents below are both in this repo
under `docs/`:

- `docs/ARCH-SMT-3.1.md` — the original architecture baseline. It assumes EtherCAT +
  CiA-402 CSP + 4kHz cycle + dual-channel hardware STO. **That hardware does not
  exist on this machine.** Read it for the AXIOMS (A0–A9) and design philosophy —
  contracts-before-silicon, fault-code-is-authoritative, reset≠fault-clear,
  physical-truth-is-typed, evidence-is-a-product-feature — all of which still apply.
  Do NOT take its EtherCAT/4kHz/STO specifics as literal requirements for this
  machine; see "Adaptations" below for what replaces them.
- `docs/legacy-system-report.md` — reverse-engineered documentation of the CURRENT
  working machine: STM32F407 controller, proprietary RS-232 binary protocol,
  4 axes (X/Y/Z/R), Hikvision + Halcon vision, and — important — the actual tuned
  calibration data (feeder coordinates, nozzle offsets, camera calibration, PCB
  height-warping grid, component footprint library). This data must be migrated,
  not thrown away.

## Hardware — explicit decision, do not revisit without asking

The owner has explicitly decided **not** to replace the motion hardware right now:
- **TWO controllers, not one** (owner-confirmed 2026-09-12). Both STM32-class boards on
  two separate subnets, each with its own UDP command port:
  | board | address:port | owns |
  |---|---|---|
  | gantry | `192.168.1.116:1000` | X, Y (and probably the conveyor rails — owner's reading, unconfirmed) |
  | head | `192.168.2.116:2000` | Z, R, the vacuum / purge valves, the feeders |

  The earlier reading — one board answering on two ports — was wrong, and
  `docs/udp-protocol.md` §1 records how the decompilation said so all along. ⚠ It also
  means a stop commanded over one link **does not reach the other board**; only the
  E-stop stops both.
- **Neither board will be reflashed. Both keep their factory firmware** (owner decision,
  2026-09-12). The head board's firmware could not be read out over SWD, and Gate 3 of
  `docs/commissioning-gates.md` forbids erasing a chip whose image is not backed up — so
  the decision is to leave both boards alone and drive them over UDP in their own
  protocol. That is not a fallback: it is the path `docs/live-udp-validation.md` already
  proved on 2026-09-10, when this software moved the real gantry through vendor firmware
  with no reflash.

  Consequences: `firmware-stm32f407` and `smt-firmware` are **not the near-term path**.
  They stay in the workspace as the later option, and nothing in the near-term plan
  depends on them. The near-term host speaks the vendor protocol, which makes the
  head board's command grammar the single blocker for half the machine.
- Legacy report's claim of RS-232 @ 115200 with a framed binary protocol (0xAA55 header /
  0x0D0A trailer): **superseded** — the live link is UDP/ASCII on both boards.
- 4 servo/stepper axes: X, Y (gantry), Z (nozzle), R (theta/rotation).
- Pneumatic valves (HIGHEND H1O3-DM, 24VDC) for vacuum pick / purge blow, driven by
  relay outputs on the same board.
- A hardware E-stop that cuts motor power directly (independent of firmware) **is
  installed and working** — owner-confirmed 2026-09-07: it cuts the power path, and the
  controller will not run until the button is released. Single channel; no dual-channel
  STO, no safety PLC, no EDM, no guard interlock. Which MCU input carries its state is
  not yet mapped in our own firmware. Flag the *remaining* residuals in any
  safety-relevant code path; do not claim safety functions that are not fitted.

Do not propose EtherCAT, CiA-402 drives, or other hardware replacement. If you
believe the current hardware is a hard blocker for a specific requirement, say so
explicitly and ask — don't route around it silently.

## Adaptations already decided (do not re-litigate)

- Language: **Rust**, both for firmware (STM32F407) and host software. Not Python,
  despite an earlier legacy migration note suggesting Python/Qt/OpenCV — that was
  superseded.
- `EthercatProof` → `SerialLinkProof`: models real UART link health (checksum
  validity, frame sequence gaps, measured round-trip latency) instead of an
  EtherCAT working-counter/DC model that has no hardware referent here.
- Control loop rate: do NOT assume 4kHz/250µs is achievable over this serial link
  (it isn't — 115200 baud physically caps frame throughput well below that). The
  axis PID/interpolation loop should run as fast as practical *on the MCU*,
  decoupled from host communication rate via a streamed trajectory buffer
  (Grbl/LinuxCNC-style: host sends checkpoints ahead of time, firmware interpolates
  between them locally). Measure actual achievable host↔MCU round-trip rate; don't
  assume a number.
- Safety: model reality rather than pretending a certified safety domain exists. The
  as-built machine is `SafetyState::HardwareEstopPresent` with `hardware_estop_wired:
  true` (2026-09-07); `SoftwareOnly` remains in the type for machines without the wire.
  See `smt-contract/src/safety_state.rs` and `docs/SAFETY-RESIDUALS.md`.
- Vision: bind directly to the native Hikvision MVS C SDK and Halcon C++ API via
  FFI — do not depend on the legacy `.NET` wrappers (`MvCameraControl.Net.dll`,
  `halcondotnet.dll`).

## What already exists (Phase 0 contract layer, in `smt-contract/`)

A Cargo workspace with a `smt-contract` crate (no I/O, per Axiom A0/A8). Phase 0 is
complete: 137 tests, clean under `cargo clippy --all-targets`, `cargo doc` and
`cargo fmt --check`. See `docs/PHASE0-CONTRACT-REPORT.md` for the decisions taken and
`docs/MIGRATION-PLAN.md` for the calibration migration.

- `time.rs` — `TimePoint` (monotonic), `WallClock` (UTC, for the archive), `CycleStamp`,
  `DurationNs`, `FrameSequence` with gap/reorder classification. The three clocks are
  deliberately non-interchangeable types.
- `physical_parameter.rs` — validating `PhysicalParameter<T>`, `ValidationState`, plus
  the other three §9 parameter kinds (`DerivedParameter`, `StructuralParameter`,
  `Identifier`).
- `safety_state.rs` — honest `SafetyState`, the `SafetyResidual` register, `ArmVerdict`,
  `ResidualAcknowledgement`. **The E-stop and the residuals around it are modelled
  here** — see `docs/SAFETY-RESIDUALS.md` for the 2026-09-07 hardware change log.
- `machine_state.rs` — typed transition function with guards over the safety snapshot and
  the runtime contract. No public mutation, no "force" escape hatch.
- `fault.rs` — 25 `FaultCode`s with stable wire numbers, `FaultPolicy` (severity,
  response, latch, isolation, reset authority), the latch **state machine**,
  set-arbitration, `FaultEngine`, `ResetRequest`, and a policy-table fingerprint that the
  profile freezes.
- `degraded.rs` — Axiom A9 quarantine as a contract with stated recovery conditions, and
  the `admits()` gate every command passes through.
- `runtime_contract.rs` — `RuntimeContract`, `SerialLinkProof`, per-axis `AxisProof` with
  honest `Option` feedback, `TimingProof`, `SafetyProof`, frozen
  `RuntimeContractLimits`. A proof that was not produced is invalid, never valid.
- `pneumatic.rs` — `ValveBank` with mutual exclusion enforced by construction, migrated
  `VacuumThresholds` (gdsj.txt 156/150 as a hysteresis band), and the pick interlock.
- `conveyor.rs` — the three rails (前段进板 / 贴片段传板 / 后段送板), the SMEMA-style
  inline handshake, and the signal tower. `SensorReading::NotFitted` keeps "cannot see"
  apart from "sees nothing", and `TransportGap` carries the unmapped clamp as data. Every
  transport command goes through the same arm gate as the rest of the machine, and a stop
  is never refused.
- `head.rs` — which head may pick: nozzle fitment, the operator's 吸嘴屏蔽 mask, and the
  measured-offset gate. `HeadBank::as_built()` has `usable_count() == 0` because no head
  has been measured against the flight camera yet, and an invented offset is a fabricated
  calibration.
- `conveyor.rs` is driven automatically by `smt_supervisor::board_cycle`: take a board
  from upstream, hold it, place, hand it downstream, repeat, with a bound on every wait so
  a blocked line is reported rather than looking like patience. ⚠ Arrival is dead
  reckoning until the placement-section board sensor is mapped
  (`docs/SCHEMATIC-WORKSHEET.md` §5b).
- `stations.rs` — the reject (抛料位置), park (关机坐标) and nozzle-change positions, and
  `PartDisposition`: what happens to a part vision refuses. Every station is `NotTaught`
  on this machine, and an untaught reject position **blocks production** — a job that
  cannot discard a part has no legal move left when vision refuses one.
- `evidence.rs` — `PlacementProvenanceRecord` with integrity validation, four distinct
  hash newtypes, hex-serialised `ContentHash`.
- `migration.rs` — the legacy calibration data that the report states, plus every gap in
  it as data (`MigrationGap`), which gates the profile freeze.
- `profile.rs` — `FrozenMachineProfile` and the `freeze` gate (§9).

## What's still open / needs your judgment

- ~~Which board does the new firmware replace?~~ **Decided 2026-09-12: neither.** See the
  hardware section — both boards keep their factory firmware.
- **The head board's datagram grammar is the one blocker for half the machine.** Z, R,
  the valves and the feeders cannot be commanded; `smt_link::udp::MachineLink::jog`
  refuses them by name rather than guessing. What is already known statically
  (`docs/udp-protocol.md` §10) is more than it sounds: the **shape** is confirmed —
  `<code><signed int><letter(s)>`, the same `"00"` family as X/Y — and `00<v>z` for Z is
  *structurally* confirmed, not inferred. What is missing is only the **letters and
  codes** (Z, R, vacuum, blow, home), which are ConfuserEx-encrypted literals.

  Three ways to close it, in order of preference:
  1. **Run the decryptor.** §10.2 says it "cannot be run here (no .NET runtime)" — that
     was about this analysis environment, not about feasibility. The machine's host now
     runs Ubuntu with `mono-complete`, so the routine can simply be executed against each
     string id. ⚠ Needs a surviving copy of the vendor assembly; the Windows host was
     wiped on 2026-09-12, so this depends on a backup, an installer, or the vendor.
  2. **A port-2000 capture**, filtered on `host 192.168.2.116` — needs something that
     still drives the head board, which the wipe removed.
  3. **Careful probing on the real board**, one letter at a time, nozzle parked, nothing
     underneath, hand on the E-stop — the same way the X grammar was confirmed.
- Is the R-axis a true closed-loop servo or an open-loop stepper? The legacy report
  says "Servo/Stepper" ambiguously. If it turns out to be open-loop, `MotionProof`
  and fault detection for that axis need to reflect the lack of position feedback
  honestly (no following-error detection is possible without an encoder).
- Exact legacy frame payload layout per command ID (opcode table is in
  `docs/legacy-system-report.md`, but exact byte layout of payloads — e.g. is
  position a float32, fixed-point, or step count? — needs to be confirmed against
  either the legacy `.hex` firmware (if you can extract/disassemble it) or by
  logging live serial traffic from the working machine before replacing it.
- Baud rate increase (460800/921600) is a free win if the wiring supports it — test
  it, don't assume it works.

## Immediate task

1. Read both docs in `docs/`.
2. Review the existing `smt-contract` skeleton and extend it: finish `evidence.rs`
   (Placement Provenance Record, section 10 of ARCH-SMT-3.1, adapted — no EtherCAT
   cycle_id, use `CycleStamp`), and add the pneumatic valve / vacuum interlock types
   referenced by `fault.rs::FaultCode::VacuumDrop` but not yet modeled as a domain
   type.
3. Do NOT start on firmware or host binaries yet — confirm the contract layer is
   solid first (this repo owner wants no unnecessary rework from a shaky
   foundation).
4. Write a migration module/plan for the legacy calibration data (feeder
   coordinates, nozzle offsets, camera calibration, height-warping grid) into
   `PhysicalParameter<T>` values tagged `ParameterSource::MigratedLegacyCalibration`.

## Non-negotiable

Flag the standing safety residuals every time you touch a safety-relevant code path.
Do not let them quietly disappear from comments/docs as the codebase grows.

The residuals are whatever `SafetyResidual::AS_BUILT` currently says, and today that is:
single-channel safety wiring, no external device monitoring, no guard interlock — plus
the fact that **the E-stop needs a person**, so nothing stops this machine automatically
except software that may itself have failed.

A `⚠` note may be **rewritten only to track a confirmed hardware change, recorded in
`docs/SAFETY-RESIDUALS.md` first**. It may never be softened or dropped because the code
got tidier. The E-stop notes changed on 2026-09-07 under exactly that rule: they had
become false, and a false safety note is worse than none — it teaches the next reader to
discount the `⚠`.
