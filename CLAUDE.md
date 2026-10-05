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

⚠ **Corrected 2026-09-18.** This section used to open "the owner has explicitly decided
**not** to replace the motion hardware right now". That is no longer true of the **gantry
drive train**: all three gantry servos and their drives — X, Y1 and Y2 — have been replaced
with **Delta ASD-A2-0421-F** drives and **ECMA-C20604RS** motors (owner, 2026-09-18). It is
still true of the **controllers**, which is what the rest of this section is about. The
change is logged in `docs/SAFETY-RESIDUALS.md` and detailed in `docs/HARDWARE-FINDINGS.md`
§6, in that order, as the standing rule at the bottom of this file requires.

⚠ **Corrected again 2026-09-26 — the Delta drives are no longer fitted.** The owner bought
replacement drives **from the machine's own factory**, the same family as the originals, so
the gantry now runs **`PS100` drives** with the Delta motors set aside. He has also **removed
the `ZMC304X-1`** and wired the drives back to the **vendor gantry board** (`192.168.1.116:1000`).
Both changes are logged in `docs/SAFETY-RESIDUALS.md` (2026-09-26) and detailed in
`docs/HARDWARE-FINDINGS.md` §8, in that order, as the standing rule at the bottom of this file
requires.

✓ **That retires the `-F` blocker**, which used to stand here as the project's top blocking
note: an `ASD-A2-0421-F` is the DMCNET model and has no pulse input (manual p. 1-6 model-type
table, p. 3-79 note 5 "A2-F only supports DMCNET mode"). The finding was correct about the
Delta hardware and is **moot**, because that hardware is not fitted. It stays on the record in
`docs/HARDWARE-FINDINGS.md` §8.1 — it is why the exchange happened.

⚠ **The safety conclusion is unchanged, by a different route.** The `PS100` has **no `STO`**
— no safety function at all. "No drive this machine can use adds a safety function" was true
of the Delta lineup and is true of what is now fitted.

⚠⚠ **And the 5 V question was answered by connecting rather than by measuring.** A `PS100`'s
`PULS±`/`SIGN±` inputs are destroyed above 5 V (`docs/MOTION-CONTROLLER-SELECTION.md` §4.4.3).
What the vendor board emits at its pulse headers was never measured, and the drives are now
wired to it. That is a one-way test and it has already been taken.

⚠ The old drives' electronic gear ratio is what made `QsDsumaT9L = 100 pulses/mm` true, and
it is gone. On a `PS100` that scale is **`PA11`** (`电机每旋转1圈的指令脉冲数`, factory default
`10000`), or `PA12`/`PA13` when `PA11 = 0`. Until it is set and **verified with a ruler**, every
migrated coordinate — feeder positions, nozzle offsets, the initial stop position — is
expressed in a unit this project cannot vouch for. ⚠⚠ And Y1 and Y2 must carry *byte-identical*
values: a mismatch twists the gantry, and `docs/HARDWARE-FINDINGS.md` §3 records that
**nothing detects racking**.

⚠⚠ **The default does not reconcile with the migrated number.** At `PA11 = 10000`, one motor
revolution is 10000 command pulses, so `100 pulses/mm` requires **100 mm of travel per motor
revolution**. §3 has the chain as motor → timing-belt reduction → ball screw, and a 10 mm lead
at 1:1 gives 10 mm/rev. One of the three — the belt ratio, `PA11`, or the migrated figure —
is not what this project thinks it is, and only a ruler settles which.

⚠⚠ **`PA53` (`伺服强制使能`) `= 1` energises a gantry servo from the drive keypad**, bypassing
the `SON` input and every interlock in the path. Useful as a bench test, done with a hand on
the E-stop, set back to `0` afterwards. ⚠ `PA20` (`驱动禁止输入无效`) also ships at `1`, which
**disables the drive's own `CWL`/`CCWL` travel limits** — so with neither controller enforcing
a limit either, an as-shipped `PS100` has hardware travel limits off at both ends of the chain.
See `docs/SAFETY-RESIDUALS.md` 2026-09-26.

⚖ **Also 2026-09-26, later the same day: the owner is exchanging the `-F` Delta drives for
`-L`.** Decided, **not fitted** — the machine as it stands still has `PS100` drives on the
vendor board. Both drive sets are therefore live in the documentation and neither has been
retired; `docs/HARDWARE-FINDINGS.md` §9.2 tabulates what differs. Logged in
`docs/SAFETY-RESIDUALS.md` (2026-09-26, later entry) first, per the standing rule.

⚠⚠ **The racking argument for Delta is void on the present topology.**
`docs/HARDWARE-FINDINGS.md` §7 ranked racking detection first among the things separating
Delta from the `PS100` — but its mechanism was the **`ZMC`'s** `EA±`/`EB±`/`EZ±` encoder
inputs, and the `ZMC` was removed this week. The vendor gantry board has **no encoder inputs
of any kind**, so a `-L`'s `OA`/`OB`/`OZ` outputs have nowhere to land. The exchange restores
the *possibility* of closing that residual, conditional on a second decision that has not been
taken. ⚠ Racking stays undetected on every topology currently described here.

⚠ **Measure the vendor board's pulse-header voltage before wiring the Delta drives.** For the
`PS100` that number was answered by connecting; for the Delta it decides the wiring (`PULL HI`
is drawn from 24 V throughout the manual). See `docs/HARDWARE-FINDINGS.md` §9.3.

⚠ **`DI6 (32)` `NL`, `DI7 (31)` `PL` and `DI8 (30)` `EMGS` are contact-B on a Delta — an open
input is an alarm**, and this machine's limit switches are read by the gantry board, so all
three float. Tie them to `COM− (45)` or set `P2-15 = P2-16 = P2-17 = 0`. ⚠⚠ Zeroing `P2-17`
disables the drive's own `EMGS` input: a **recorded decision**, not a commissioning shortcut.

✓✓ **The Delta catalogue is now in the repo's evidence** (`ASDA-A2` catalogue, 2023, owner-supplied
2026-09-26). `docs/HARDWARE-FINDINGS.md` §10 carries the **complete `CN1` block** off Delta's
own PT-mode wiring diagram (p. 31), including the encoder outputs this project could not cite:
`OA 21`/`/OA 22`, `OB 25`/`/OB 23`, `OZ 50`/`/OZ 24`, `OCZ 48`. ⚠⚠ That closes the **citation**,
not the residual — those outputs still have nowhere to land without the `ZMC`.

⚠⚠ **The same read corrected this repo's `CN2` table on three of five pins.** §3 has carried
`T+` at pin 1, `+5V` at 7, `GND` at 8 since 2026-09-18; Delta's catalogue gives **`T+` 5,
`T−` 4, `+5V` 14/16, `GND` 13/15** in four independent diagrams. The catalogue supersedes it
(§10.2), with both readings kept side by side. **`+5V` on the wrong pin destroys the motor's
encoder** — so no `CN2` on this machine is hand-soldered; buy `ASD-ABEN0003` (§10.4).

✓ **`ECMA-C20604RS` decodes as incremental, 17-bit** (catalogue naming note) — no battery box,
and ~0.08 µm at a 10 mm lead against the host's 10 µm command step, which **strengthens** §3c's
conclusion that the imprecision is upstream of the servo.

⚙ **2026-09-26, fourth decision: motion moves to the `ZMC`.** Owner — *"the vendor board no
longer matters, because the command is going to the `ZMC`."* ⚠ Stated direction, **not fitted**:
the `ZMC304X-1` was removed from this machine earlier the same day and has not been refitted.
`docs/HARDWARE-FINDINGS.md` §11, logged after `docs/SAFETY-RESIDUALS.md` (2026-09-26, fourth).

✓✓ **This is the second decision racking detection was waiting on.** §9.1 said a Delta `-L`'s
encoder outputs had nowhere to land without the `ZMC`. With the `ZMC` back, `OA`/`OB`/`OZ` go
into its `EA±`/`EB±`/`EZ±` inputs and `Y1` can be compared against `Y2`. ⚠ **A plan, not a
protection** — nothing wired, no threshold chosen, and racking is **undetected today**. ⚠ It also
holds only with the Delta: a `PS100` returns `OZ±` only.

⚠⚠ **§9.6's open-collector wiring recipe is now the wrong one.** It assumed the vendor board as
pulse source. The `ZMC` emits **5 V differential line driver** (its manual §2.2.8.2, and the
seller's `5V的`), which matches Delta's line-driver input — the one whose option box prints
*"It requires 5V power supply only. Never apply a 24V power supply."* That path needs **no
`PULL HI` jumper and no level converter, and runs at 500 kpps instead of 200**. The corrected
map is §11.2. ⚠ The measurement survives as a confirmation: meter `PUL+` (DB26 23) to `GND` (24)
before wiring.

✓✓ **Measured 2026-09-26: it reads 5 V.** The owner metered it and connected it. The pulse-path
voltage moves from two documents to **a measurement on this unit**, and the documents were
right. **No level converter is needed on the pulse path** — the last electrical unknown between
this project and a wired gantry, closed by measurement. `docs/SAFETY-RESIDUALS.md` 2026-09-26
(sixth), which also records the assumption that the reading was taken on the `ZMC`'s `PUL+`
rather than on the vendor board's headers.

⚠⚠ **A correct pulse voltage says nothing about what is connected to what.** §12.1's rewiring
hazard is unaffected and may now be *in place* rather than pending: if the vendor board's pulse
wiring was not removed first, **two line drivers now sit on one differential pair**, which is an
electrical fault, and a stale datagram to `:1000` commands an axis the `ZMC` also commands.
⚠ The enable line is still unspecifiable — **whether the `ZMC`'s outputs are NPN or PNP is
recorded nowhere in this repo** (§12.4) — and hardwiring `DI1 (9)` to `COM− (45)` to get moving
permanently energises a gantry servo with no controller in the path.

⚠⚠ **But the gantry board has five jobs and this moves one.** It owns X, Y, **the feeders**, the
conveyor and its clamp, and the vacuum pump. `migration.rs` records **80 feeder positions**;
the `ZMC304X-1` has **12 general outputs**. 80 feeders, 3 rails, a clamp and a pump do not fit
in 12. Until something else is identified to drive them, **the vendor board stays in the
architecture** — including the note that a stop over one link does not reach the other board.

⚠ **And three things the vendor firmware did silently become this project's problem**: homing
and the **initial stop position** (§10.37's ok-handshake push becomes moot for motion — the
behaviour it produced is now ours to implement), travel limits (the `ZMC`'s 24 inputs exist;
nothing reads them yet), and `Y1`/`Y2` coordination on a `-1` that cannot interpolate.

The controller decisions below stand unchanged:
- **TWO controllers, not one** (owner-confirmed 2026-09-12). Both STM32-class boards on
  two separate subnets, each with its own UDP command port:
  | board | address:port | owns |
  |---|---|---|
  | gantry | `192.168.1.116:1000` | X, Y, **the feeders**, the conveyor and its clamp, the vacuum pump |
  | head | `192.168.2.116:2000` | the twelve Z lifts, the twelve rotations, the 24 valve outputs, the purge |

  ⚠ **Corrected 2026-09-13.** This table used to put the feeders on the head board and the
  conveyor rails on the gantry as "the owner's reading, unconfirmed". The feeder half was
  wrong: every feeder-advance datagram goes to `:1000` (`docs/udp-protocol.md` §10.21), as
  do `102D` / `101D` board-in / board-out and the clamp cylinder. The conveyor half of that
  reading is now confirmed rather than assumed. The rail-*width* command `10<units>B` is on
  `:1000` too, though its board-size→width mapping is still open.

  The earlier reading — one board answering on two ports — was wrong, and
  `docs/udp-protocol.md` §1 records how the decompilation said so all along.

  ⚠⚠ **Hardened 2026-09-26: two links became three.** The owner settled the split —
  *"the feeders and the vacuum stay on the vendor board; only the gantry and its axes move to
  the motion controller."* So the gantry board keeps the **feeders (80), the conveyor and its
  clamp, the vacuum pump and the rail width**, and **X / Y1 / Y2 move to the `ZMC304X-1`** on a
  third link. `docs/HARDWARE-FINDINGS.md` §12, logged after `docs/SAFETY-RESIDUALS.md`
  (2026-09-26, fifth).

  ⚠⚠ **A stop must now reach three independent controllers over three independent links, and
  only the E-stop reaches all three.** Any software stop that fails to fan out to all three
  leaves part of the machine running — and the part that keeps the *gantry* moving is now a
  different device from the part that keeps a *nozzle* down on a board. ⚠ `smt-contract`'s arm
  gate and `degraded.rs` admission check are **per-command, not per-link**; nothing models
  "a stop was accepted by two of three controllers". That is a gap to close in code.

  ⚠⚠ **Rewiring hazard, live this week.** The drives were wired back to the vendor gantry
  board on 2026-09-26, and that board's X / Y1 / Y2 pulse headers are still there with firmware
  that still believes it owns three axes. **The vendor board's pulse wiring comes off before
  the `ZMC` goes on** — two line drivers on one differential pair is an electrical fault, and a
  stale datagram to `:1000` would command an axis the `ZMC` is also commanding.
  **Disconnect, label, then wire** (§12.1; §3d records the cables were cut and that unlabelled
  bundles make X / Y1 / Y2 indistinguishable).

  ✓ This also closes §11.4's arithmetic worry: 80 feeders were never going to the `ZMC`'s
  12 outputs. And it makes **homing and the initial stop position unconditionally this
  project's problem** — §10.37's ok-handshake push keeps its link-up half and loses its motion
  half, since that board no longer moves the gantry.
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

Do not propose EtherCAT, CiA-402 drives, or replacing the **controllers**. If you
believe the current hardware is a hard blocker for a specific requirement, say so
explicitly and ask — don't route around it silently. ⚠ The servo drives were the one
exception, and not by anyone's design: a `-F` Delta could not be driven at all, and saying so
was exactly the "say so explicitly and ask" this paragraph asks for. **That exception closed
on 2026-09-26** — the fitted drives are `PS100`, which take a pulse train from the vendor
board. The drives are back inside the "do not revisit without asking" rule along with
everything else.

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
- `smt_link::zmc` (2026-10-05) — the host side of the **third** link, the `ZMC304X-1` that owns
  X / Y1 / Y2 since the 2026-09-26 split. `zbasic` renders the ZBasic command strings behind a
  one-method `ZmcConsole` trait (no FFI in the repo: the headers are not held, and
  `MOTION-CONTROLLER-SELECTION.md` §14's "the headers, or nothing" stands); `scale` carries
  pulses/mm with its provenance and refuses to call an unmeasured figure authoritative; `sim` is
  a four-axis controller in memory with trapezoidal move timing; `gantry` is X with **Y1/Y2 as a
  commanded pair**, plus homing, the initial stop position, real soft limits, the `FWD_IN` /
  `REV_IN` switch-limit inputs, and a stop that is never gated. Live motion needs a
  `LivePermit`, which reports **every** unmet precondition and has no `force`.
  See `docs/zmc-motion.md`.
  - ✓✓ **`ATYPE = 7` is understood as of 2026-10-05**, which closes
    `docs/HARDWARE-FINDINGS.md` §15.6 and §15.7's conditional: `7` is pulse + direction **with
    the `EZ` index input** — correct for a `PT`-mode Delta, and the axis type the precise
    switch-then-index homing modes require. `AxisType`, `DatumMode` and `StopMode` are typed;
    `configure` **reads** `ATYPE` and refuses a non-pulse axis, and never writes it.
    ⚠ Provenance is Zmotion's published documentation via search, not a manual in this repo —
    the ZBasic PDF supplied on 2026-10-05 was a **different ZBasic** (a 1987 Zedcor BASIC
    compiler, a name collision with no motion content). So the transcript diff against
    `ZDevelop`'s own terminal stays the check before the first live command.
  - ⚠⚠ `home` refuses **before the first `DATUM`** when the mode needs a `Z` signal the axis
    cannot see, or a datum switch no input carries — the latter would run an axis at full
    `SPEED` into the end of its travel on a machine with no hardware limit at either end.
  - ⚠⚠ **The supplied `zmotion.dll` (`3.7.9.89`) does not unblock the binding, and it is
    32-bit.** Its 232 `ZMC_*` exports confirm `ZMC_OpenEth` / `ZMC_Close` /
    `ZMC_DirectCommand` / `ZMC_SetTimeOut` exist and carry **no type information** — none
    C++-mangled, none `__stdcall`-decorated, no `.pdb` — so §14's "the headers, or nothing"
    still stands. ⚠ And `PE32`/`i386` cannot share a process with the **64-bit** Hikvision
    MVS and Halcon libraries this file commits to binding: ask Zmotion for the **64-bit**
    DLL plus `zmotion.h` / `zmcaux.h` at a matching version, rather than deciding the
    vision architecture from a DLL. See `docs/zmotion-dll-findings.md`.
- `smt_link::stop` (2026-10-05) — closes the gap this file names: one stop fanned out to all
  three controllers, every target attempted whatever any one of them does, and "accepted by two
  of three" representable. A failed send is recorded as **unknown**, never as "did not stop".
- `smt_supervisor::throughput` (2026-10-05) — components per hour the **IPC-9850** way, over all
  elapsed time. The basis lives inside the type, so a figure predicted from commanded motion
  cannot be quoted as a measured rate. ⚠ The measured figure is correctly unavailable: nothing
  has been placed under this software.
- `smt zmc-dry-run` (2026-10-05) — the real plan's X/Y path against the simulated controller:
  the command transcript, the commanded cycle time, the throughput it implies, and every
  precondition a live run is still missing. ⚠ It moves nothing and proves nothing about the
  wire; `DPOS` advancing in a simulator is two steps removed from a pulse edge leaving a
  connector.

## What's still open / needs your judgment

- ~~Which board does the new firmware replace?~~ **Decided 2026-09-12: neither.** See the
  hardware section — both boards keep their factory firmware.
- ~~The head board's datagram grammar is the one blocker for half the machine.~~
  **Closed 2026-09-12/13.** The vendor assembly survived, its ConfuserEx string table was
  decrypted, and the grammar was read out of the IL — the twelve lifts (`00<steps><A…N>`),
  the twelve rotations (`00<steps><a…n>`), the 24 valve outputs (`00<n>q` / `00<n>k`), the
  purge (`1022r` / `1032r` + `10<t>Q`), the feeders (`01<n>k` / `01<n>q`, on the **gantry**
  link) and the conveyor (`102D` / `101D`, clamp `10182k` / `10182q`). See
  `docs/udp-protocol.md` §10.4–§10.21.

  ⚠ What replaced it is a different kind of gap, and it is worth naming precisely so nobody
  reads "the grammar is known" as "the machine is understood". Every remaining item is a
  question of **meaning**, not of syntax:

  - ~~Which valve is which.~~ **Closed 2026-09-13** (§10.29): two banks of twelve, both in
    nozzle order with no offset. `001`…`0012` is the vacuum (bank A, what `开真空` drives);
    `0013`…`0024` is the **blow-off**, nozzle 1…12 — proved the same day (§10.30) from all 108
    frames: every pair sits behind the vendor's `吹气` checkbox and takes its gap from the
    blow-time box. ⚠ Its **polarity** is still open: the order is `k` then `q`, backwards for
    a puff under `q` = on, so this project emits the vendor's pair verbatim and offers no
    on/off for a blow valve.
  - ⚠ **The blow time is one number in two places.** `10<t>Q` sends it to the board *and* the
    same figure is the host-side gap inside each pulse. Honour only one and the host drifts
    out of step with the controller by the difference. `HeadValve { bank, nozzle }`
    replaced the bare index, so every valve command names its nozzle and can be checked
    against a per-nozzle interlock.
  - ⚠ **`gdsj.txt` holds one number and two quantities claim it.** The rail-width handlers
    write the PCB width into that file; this project reads `156` out of it as a vacuum ADC
    threshold, on the report's word alone, and the paired `150` is not in the file at all.
    156 is also an ordinary board width in mm. Recorded as a **blocking** `MigrationGap`
    (`gdsj.txt:line1`) rather than resolved by preferring one guess — one line of IL settles
    it.
  - **The Z lift scale.** 100 pulses/mm, *read* from the configuration file and checked by
    nothing. It is the axis that moves toward the board. §10.19 found that the lift reports
    its position back, so this is passively measurable — that measurement has not been done.
  - **What the board does with `12<n>` on port 1000.** The *number* is settled — it is the
    pick batch's part count, from column 7 (`分组`) of the placement grid, clamped to twelve
    (`docs/udp-protocol.md` §10.23). What is not settled is whether the board reads it as
    advance steps or as parts to prepare, whether the `01` channel is still needed beside
    it, and what the vendor counter's **initial value** is — a batch of one part sends
    `121` or `120` depending on it. Only the board can answer the first two.
  - ~~The rail-width mapping / `It1dyKDBuC`~~ **Closed 2026-09-13** (§10.29): the command is
    `10<±mm×400>B` to the gantry, a **signed movement** rather than an absolute width, and
    the scale is `Bmc` — column 4 of line 2, which the documentation had listed as unused.
    ⚠ That **corrects §9.6 by a factor of four**: the captured `1012800B` is 32.00 mm, not
    128.00. What remains open is the rail *stroke*, which the vendor's
    `PCB宽度超过轨道行程` check compares against and this project does not hold.
  - ~~`rGmQGKm0Z`, the placement cycle itself~~ **opened 2026-09-13** (§10.26): seven
    datagrams ending `101r` to **both** boards. And the reset-complete block is opened too
    (§10.27). ⚠ **But `ok` is not that message** — §10.38: `ok` is the *gantry's link-up*
    (`主控通信成功`, sets `XLq7g44Fyy`) and `OK` is the head's; they arrive unprompted at
    connect. `ok` merely falls *through* into the clearing block. **`p`** is what means a
    reset finished. That was a live bug: the console's Reset-complete line accepted `ok` and
    would have reported a successful reset at link-up. What remains unopened is what
    makes the board emit `z1`…`z12`.
  - ~~The pick half of the placement cycle has not been read.~~ **Read 2026-09-13** (§10.35):
    `00<n>k` → `Sleep(yKK7qJYNjd[n])` → Z, with the twelve pick frames going out as a
    **burst** where the place frames are spread. It opens with `k`, which is a fifth
    independent behaviour putting `k` = open — from the one site that could most cleanly have
    killed that reading.
  - ~~Two per-nozzle delay arrays whose source is untraced.~~ **Closed the same day, against
    the claim**: both arrays are **all zeros** at all 132 sites, so both `Sleep`s are
    `Thread.Sleep(0)` — a yield, not a wait (§10.35). ⚠ I had called them "tuned calibration
    nobody knew existed" and invoked this file's rule about preserving it. The per-nozzle
    *structure* was real and the content was not. The `fzku.txt` lead built on it is dead,
    not pending.
  - ⚠ **The vendor puts no delay between opening a nozzle's vacuum and moving Z.** The only
    real pauses in a pick-place are the blow time and the feeder interval. A reimplementation
    that adds a settle delay is diverging from proven behaviour — possibly rightly, but as a
    decision, not an inheritance.
  - ⚠⚠ **The gantry parameter set is pushed on every `ok` handshake, and this software has
    never sent it** (§10.37). `docs/udp-protocol.md` §10.20 declared "the boards persist their
    parameters" on the strength of `.ctor` and `Form1_Load` both sending zero bytes. Both
    figures are right and the conclusion was not — the push happens in the `ok` handler,
    which was never looked for. The set includes `51…S` / `52…S`, the **initial stop
    position**, and the homing speeds. ⚠ **A gantry that homes and does not know where to
    stop is exactly what its absence produces, and that is the owner's original report.**
    The console has it as the **ok-handshake push** sequence. ⚠ `:1000` only — the head board
    receives no `p` frame on that path and so must genuinely persist.
  - ⚠ **Does the board report a completed reset at all?** ⚠ Watch for **`p`**, not `ok` —
    see §10.38. As of §10.30c this was the only surviving hypothesis for the machine's behaviour, and it has no rival: all three of the
    vendor's reset paths converge on the same release, and the single state that hangs is the
    board staying silent. It is a claim about the wire, testable by listening with nothing
    sent — clear the console's signal log, command a reset, watch the **Reset complete** line
    (it decodes `ok` and `p` alike). The same run yields the `101w` → completion latency,
    which cannot be recovered from the binary at any effort because the vendor has no timeout
    anywhere in that path.
  - ⚠ **Does this machine home by camera?** `OLtNK6Gbbf` turned out to be
    `checkBox使用图像为零点` — vision-assisted homing (§10.28) — and with it ticked the reset
    sends a **seventeenth datagram**, `101r` to the gantry, after the board's `ok`.
    `vendor_reset_sequence` does not send it. This is the leading explanation for the
    owner's 2026-09-12 report that the gantry "used to stop at the beginning" and now does
    not: a step of the vendor's reset is one we omit. ⚠ Narrowed 2026-09-13 — this used to
    say "the vision search that puts it on its taught origin", and that was never supported
    (§10.30b): the block sending `101r` holds no Halcon call. What is known is that the
    vendor sends a datagram there and we do not.
    Settled by one line of `Form1_Load` — which file and offset it reads that checkbox from.
    `xjsj.txt` line 11 (a bare `True` in the camera calibration file, two lines below an
    exposure value of 200 that matches the vendor's default) is the **candidate to check**,
    not the answer.

    ⚠ §10.28's *other* claim — that a failed vision search strands the vendor's flags — was
    read backwards and is corrected in §10.30a: that block is a `catch`, and it is the path
    that **clears** them. The missing `101r` is unaffected and is still the lead.
  - **Three unnamed gantry outputs**: `10185q`, `10186k`, `10187q`, sent at the start of
    every placement cycle, in no band and in no valve family.
  - ⚠ **The pump's state contradicts itself between two vendor buttons.** `复位` sends
    `10188q` (on); `手动启动` sends `10188k` (off). Both are asserted in tests so neither
    can be quietly tidied to match the other.
  - **Machine-state gates.** `smt_app::gates` checks the plan and the data; the vendor also
    refuses to start a run on eleven facts about the machine *now* (homed, not already
    running, not paused, both links up, no limit alarm, not mid-reset). ⚠ Named in
    `smt-app/src/gates.rs` and deliberately **not** filled: gate inputs nothing populates
    would make the report claim checks it does not perform. The live machine-state source
    comes first.
  - **Reset is host state too.** `复位` clears the placement program's row pointer
    (§10.24), so anything resetting this machine must discard its place in the running job.
    A missing host-side action leaves no trace on the wire.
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
- `smt-zmc-ffi` (2026-10-05) — the real [`ZmcConsole`] backend, and the **only crate in this
  workspace that may contain `unsafe`**. The workspace sets `unsafe_code = "forbid"`; this
  crate's manifest reproduces every other workspace lint, overrides that one and adds
  `unsafe_op_in_unsafe_fn = "deny"`, so the project's whole `unsafe` surface is four `extern`
  declarations and five call sites in one directory. ✓ The two blockers
  `docs/zmotion-dll-findings.md` raised against the first (32-bit, type-free) `zmotion.dll`
  both closed the same day: the owner supplied **`zmotion.h` itself** and a **64-bit
  `zmotion.dll` (`4.8.6.64`)**, so `docs/MOTION-CONTROLLER-SELECTION.md` §14's *"the headers,
  or nothing"* is satisfied as written — every declaration carries its header line number
  (`ZMC_OpenEth` 230, `ZMC_Close` 295, `ZMC_SetTimeOut` 303, `ZMC_DirectCommand` 469).
  `#[link(kind = "raw-dylib")]` means no vendor `.lib` is needed to build; a 64-bit
  `zmotion.dll` beside the executable is needed to run. ⚠ `ZMC_ExecuteNoAck` (header line 424)
  is deliberately **not** declared — a stop that is not acknowledged is not a stop, so the
  rule is unreachable rather than remembered. ⚠ Neither the header nor the DLL is vendored
  here; the header is kept at `/mnt/project-files/zmotion-sdk/zmotion.h`. ⚠ The crate refuses
  at compile time to build for 32-bit Windows. See `docs/zmc-ffi.md`.
- `smt zmc-probe` (2026-10-05) — the real library, over the real link, commanding **nothing**:
  `?*VERSION` and fifteen parameters on each of four axes, each string printed beside its
  reply. It is the `ZDevelop` grammar diff `docs/zmc-motion.md` asks for, and it answers what
  `LivePermit` is waiting on (`ATYPE`, `UNITS`, the soft limits as held, whether
  `FWD_IN`/`REV_IN`/`DATUM_IN` are defined). A test asserts over the whole transcript that
  nothing it sends is motive. ⚠⚠ **No live-motion subcommand was added, and that is
  deliberate**: `LivePermit` gates motion on a measured pulses/mm, a confirmed axis map, Y
  gears proven identical and a named operator's acknowledgement, and this file records the
  scale as unmeasured and racking as undetected — such a command would refuse on every run
  today. ⚠ A still host is not a still machine: a controller already running a stored `BAS`
  program moves regardless of what this host sends.
- `smt-ui` + `smt_app::console` + `smt console` (2026-10-05) — the operator console, served at
  `http://127.0.0.1:8740`: Persian and right-to-left, two camera panes, the controls grouped by
  subsystem with **an explanation beside every one of them**, the pick-and-place program with
  its commanded cycle time and throughput, an ordered "what to do next" list, and a stop button
  that is never disabled. The server is `std::net` only — no web framework and no GUI toolkit,
  for the same reason `smt-link` has no serial-port crate: the workspace stays buildable and
  testable on any host. The front end renders `ConsoleState` and nothing else, so no label on
  the page is one the Rust side cannot account for. See `docs/operator-console.md`.
  - ⚠ **Binds to loopback, and `smt-ui` authenticates nothing.** A routable bind would put this
    machine's controls on the factory network; that change belongs in
    `docs/SAFETY-RESIDUALS.md` before it is made.
  - ⚠ **Nothing in it moves the machine today**, and the three reasons are already on this
    record: no UDP link to either vendor board is configured, the pulses/mm scale is
    unmeasured, and `LivePermit` refuses. Each blocked control carries that reason beside it.
    ⚠ **A disabled button is a courtesy, never a guard** — `MachineConsole::act` refuses a
    blocked action by name if it is posted directly, and a test posts one.
  - ⚠⚠ **The stop says فرستاده شد ("sent"), never "arrived."** The vendor boards speak UDP and
    acknowledge nothing, so a datagram that left the socket is sent, not landed; every stop
    outcome ends by naming the E-stop, and a test asserts the summary never says "arrived".
  - ✓✓ **The cameras are live**, through `smt-mvs-ffi` (below). The `/api/stream/{id}` route
    and the MJPEG writer were already in place behind `smt_ui::FrameSource` and nothing above
    them changed. ⚠ A pane that *cannot* show a picture still says which of four things is
    missing — no MVS runtime, no camera enumerated, no serial configured, or a configured
    serial that is absent — rather than showing a blank image or a frozen frame, and a pane
    whose stream fails **mid-run** reports the failure instead of holding its last picture.

- `smt-mvs-ffi` + `smt mvs-probe` (2026-10-05) — the FFI binding to Hikvision's
  `MvCameraControl`, and the **second and last** crate in this workspace permitted to contain
  `unsafe`: its `Cargo.toml` reproduces every workspace lint and overrides
  `unsafe_code = "forbid"`, so the whole `unsafe` surface of this project is two directories.
  `types` carries each struct with its line in `CameraParams.h`, `raw` each of fourteen
  declarations with its line in `MvCameraControl.h`, `pixel` the `MvGvspPixelType` arithmetic,
  `camera` the safe wrapper, and `source` the `FrameSource` the console consumes.
  `smt mvs-probe` is read-only — `MV_CC_GetSDKVersion` and `MV_CC_EnumDevices`, no handle, no
  open, no stream, no frame — and its product is the two serial numbers for `smt.toml`.
  See `docs/mvs-camera.md`, `docs/hikvision-sdk-findings.md`,
  `docs/SAFETY-RESIDUALS.md` 2026-10-05 (fifth).
  - ✓✓ **The headers closed it**, the same way `zmotion.h` closed the motion binding.
    `libMvCameraControl.so.4.8.2.1` had all 308 entry points and **no type information** —
    stripped, nothing mangled — and the `.NET` wrappers that came with it are excluded by this
    file's *Adaptations* rule, so `MOTION-CONTROLLER-SELECTION.md` §14's "the headers, or
    nothing" blocked it. `MvCameraControl.h`, `CameraParams.h`, `PixelType.h` and
    `MvErrorDefine.h` then arrived.
  - ✓ **Two things asked for turned out unnecessary.** No Windows x64 `.lib`:
    `kind = "raw-dylib"` builds the import table from the declarations, so nothing has to be
    linked against at build time. And no Rust JPEG encoder: the SDK's own encoder writes into
    a caller-owned buffer, and it already knows every Bayer and packed-colour format its
    cameras produce.
  - ⚠⚠ **Corrected 2026-10-05, after the owner supplied the machine's own
    `MvCameraControl.dll`: that file alone is not enough, and the export table is part of the
    contract.** The DLL is `PE32+ x86-64` (right architecture) and an **older build** — 135
    `MV_CC_*` exports against the current library's 308, GenICam `VC120` — and it does **not
    export `MV_CC_SaveImageEx3`**, which this binding first declared. `raw-dylib` resolves
    imports **when the process loads**, so an unsatisfied declaration does not fail on first
    call: it stops `smt.exe` starting. The binding now calls `MV_CC_SaveImageEx2`, which that
    DLL and the current library both export; its cost is `unsigned short` dimensions (JPEG
    capped at 65 500 px/side), and an oversized frame is **refused rather than narrowed** — a
    wrapped width encodes cleanly and shows the wrong thing. ⚠ The DLL also loads
    `GenApi_MD_VC120_v3_0.dll`, `GCBase_MD_VC120_v3_0.dll` and `MvRender.dll`, so **install
    MVS and leave its runtime folder intact** rather than hand-copying one file.
    `docs/SAFETY-RESIDUALS.md` 2026-10-05 (sixth).
  - ✓ The nine struct-layout checks are **not** behind the Windows `cfg` — a layout needs no
    library to link against — so each expected size is arithmetic over the header, written out
    in a test that runs on this workspace's Linux CI.
  - ⚠⚠ **Which camera is which is never guessed.** The SDK reports a model, a serial and an IP,
    and not which way a camera points; this machine's two point in **opposite directions**, and
    bound the wrong way round every placement correction is inverted with **nothing downstream
    to refuse it** — both pictures are well-formed, both scales plausible, every proof
    produced. So a pane is bound to a **serial** and nothing else: no default, no fallback to
    enumeration order (not stable across a reboot), and no "with one camera it must be the top
    one". An unconfigured pane says so and lists the serials it sees; one serial on both panes
    is reported as a mistake. This file's rule against invented calibration, applied to
    *identity*.
  - ⚠ A frame with `nLostPacket != 0` is **discarded**, never shown — a torn frame read as
    whole puts a fiducial in the wrong place — and `MV_OK` with a null buffer or zero length is
    a failed grab, not an empty picture. ⚠ A frame larger than the encoder can express is
    refused rather than narrowed into a `u16`.
  - ⚠⚠ **The two cameras are not the same kind: one GigE, one USB** (owner, 2026-10-05).
    `enumerate` asks for both transports together and the probe labels each row, so a person
    can tell them apart — but that is not knowing which way either points, so the serial rule
    above is unchanged and a test asserts a GigE/USB pair with no configuration still binds
    nothing. ⚠ Only the GigE camera has a stream packet size, and leaving it at the default is
    how a pane goes black: a default size on a busy link drops packets, a dropped packet makes
    a torn frame, and a torn frame is discarded. So `MV_CC_GetOptimalPacketSize` (GigE only —
    the header says it is unsupported on USB3) runs between open and start-grabbing and its
    answer goes to `GevSCPSPacketSize`. Non-fatal: a camera at its own default is worth
    having, so a failure is a reported caveat, not a refused open. ⚠ `Transport` is typed
    rather than a string because a mistyped comparison would fail *silently*, by not tuning
    the GigE camera. ⚠ The GigE camera also needs the host NIC on a subnet that reaches it,
    or it does not enumerate at all.
  - ⚠⚠ **A colour camera reports the MONO pixel class.** Every 8-bit Bayer format is built from
    `MV_GVSP_PIX_MONO` (`PixelType.h` 55–58), because one Bayer pixel is one sample. Code that
    branched on the class to decide "is this colour" would get it backwards; nothing here
    branches on it.
  - ⚠ **A picture grants no authority.** The per-camera pixel scale is still unvalidated — the
    migration recovered three scales for two cameras with no stated mapping — so every derived
    correction is non-authoritative, and `smt_vision::nine_point` against a known target is
    what closes that, not this binding. Halcon remains unbound: `smt-vision/src/ffi.rs` is now
    the Halcon half alone, and still `compile_error!`s.
