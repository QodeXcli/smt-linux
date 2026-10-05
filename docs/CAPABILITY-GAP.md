# What the professional software does, what we have, and what is missing

Date: 2026-10-05. Asked for by the owner: *"check what the high-level software can do and
make ours equal to theirs, or even better."*

Compared against: Fuji **Nexim**, ASM **SIPLACE Pro** / WORKS, and the third-party
programming tools that feed them (**VayoPro-SMT Expert**), plus the two line-integration
standards those machines speak — **IPC-HERMES-9852** and **IPC-CFX (IPC-2591)**. Sources at
the end.

---

## ⚠ Read this first: the honest order of work

A feature list is the wrong thing to optimise against right now, and saying so is more useful
than a long table.

**This software has never placed a part.** `smt_supervisor::throughput` reports the measured
rate as correctly unavailable for exactly that reason. Nine things on this machine are
unmeasured or untaught, every one of them blocks a first real placement, and **not one of them
is a software feature** — they are a ruler, a hand-turn test, two drive parameters, a few
wires and a teach operation. Until they are done, adding an ODB++ importer makes this project
better at *describing* boards it cannot place.

So this document has two halves, and the order is not negotiable:

| | what it is | who can do it |
|---|---|---|
| **Part 1** | the nine measurements and teaches that stand between here and one placed part | a person at the machine |
| **Part 2** | the capability gap against professional software | this project, in code |

Part 2 is real and worth doing, and two items in it are where *"better than theirs"* is
genuinely reachable. But a machine that places one part correctly beats a machine with a
beautiful optimiser and an unmeasured pulse scale.

---

## Part 1 — what stands between here and one placed part

Each of these is already on the record; this is them in one list, in the order a person at the
machine would work through them.

1. **pulses/mm, with a ruler.** The migrated `100 pulses/mm` belongs to drives that are not
   fitted. Nothing downstream can be trusted in millimetres until this is measured.
   ⚠⚠ `CLAUDE.md` records that the factory default does not reconcile with the migrated
   number by a factor of about 100 — so one of the belt ratio, the drive parameter or the
   migrated figure is not what this project thinks it is.
2. **Which `ZMC` axis is X, Y1, Y2** — the hand-turn test. Assumed today.
3. **The two Y drives' electronic gear, proven byte-identical.** A mismatch twists the gantry
   and ⚠⚠ **nothing detects racking**.
4. **Travel-limit and datum switches wired to the controller's inputs.** The `ZMC`'s 24 inputs
   exist; nothing reads one yet, and the drives ship with their own limits disabled.
5. **The two camera serials**, from `smt mvs-probe` into `smt.toml`. ⚠ Which camera looks
   *down* is not derivable by software — see `docs/mvs-camera.md`.
6. **The nozzle offsets, measured against the flight camera.** `HeadBank::as_built()` has
   `usable_count() == 0` today, because an invented offset is a fabricated calibration.
7. **The reject (抛料) position, taught.** ⚠ An untaught reject position **blocks production**:
   a job that cannot discard a part has no legal move when vision refuses one.
8. **The per-camera pixel scale**, via `smt_vision::nine_point` against a known target. Three
   scales were recovered for two cameras with no stated mapping, so every correction is
   non-authoritative until this is done.
9. **`gdsj.txt` line 1** — one number that two quantities claim (a vacuum ADC threshold, or a
   PCB width). One line of the vendor IL settles it; it is a blocking `MigrationGap` rather
   than a guess.

Plus one finding that is answered the same way: **135 of 2160 planned moves have positive X**
against the migrated `-660…0 mm` envelope, so either the legacy soft-limit signs or the job
fixture's coordinate convention is wrong.

---

## Part 2 — the capability gap

### 2.1 Where we already match or beat them

Not listed to flatter the project — listed so the gap list below is believable.

| capability | professional | here |
|---|---|---|
| Placement traceability | component-level records, per machine | ✓ `evidence.rs` — `PlacementProvenanceRecord` with integrity validation and four distinct hash newtypes. **Stronger than most mid-tier software ships.** |
| Throughput reporting | CPH, often computed on best-case motion | ✓ `smt_supervisor::throughput` — **IPC-9850**, over all elapsed time, with the basis *inside the type* so a predicted figure cannot be quoted as a measured rate. ⚠ This is a place we are already stricter than the vendors. |
| Material / lane stock | feeder quantity tracking | ✓ `smt_job::material` — `MaterialLedger`, per-lane stock, consumption, shortfall and "certain stoppage" reporting |
| Fault model | error codes, vendor-defined | ✓ `fault.rs` — 25 codes with stable wire numbers, latch state machine, reset authority, a policy fingerprint the profile freezes |
| Panel / array boards | standard | ✓ `smt_job::panel` — `PanelArray`, instances, bounds |
| Multi-head batching | standard | ✓ `smt_planner::batch` — head assignment, `gantry_trips_saved()` |
| Safety honesty | a certified safety chain is assumed | ✓ modelled as it actually is, residual by residual. ⚠ That is not a feature, it is this machine not having one. |

### 2.2 The gaps, in the order I would close them

#### ① Placement-order and feeder-slot optimisation — **the throughput lever**

- **They:** optimisation assistants that assign components to feeder slots, minimise nozzle
  changes, balance work across heads and lanes, and sequence placements to cut gantry travel.
- **We:** `Strategy::FileOrder | GroupByFeeder`, plus a batcher that fills the head. That is
  a sensible floor and it is not an optimiser.
- **Gap:** no feeder-slot *assignment* (which reel goes in which slot, given the board), no
  nozzle-change cost in the objective, no travel-minimising sequencer.
- **Why first:** the owner's stated goal is *maximum speed the mechanics can deliver*. This is
  the only item on this list that changes CPH without touching hardware, and the dry run
  already prints commanded cycle time, so the gain is **measurable before anything moves**.
- ⚠ And it is where *"better than theirs"* is actually reachable: their optimisers are
  closed-source heuristics, and the objective here is an explicit cost model over a simulated
  controller we already have.

#### ② CAD / BOM import — **the data-in lever**

- **They:** ODB++, IPC-2581, Gerber + BOM, with automatic package matching, polarity and
  centre correction. VayoPro claims >90% less programming time.
- **We:** CSV (`smt_job::csv_import`) and the legacy vendor format.
- **Gap:** no ODB++, no IPC-2581, no BOM↔CAD matching against the migrated package library.
- **Why second:** it is where an operator's hours actually go, and it is pure software with no
  hardware precondition — so it can be built while Part 1 is still open. IPC-2581 is an open
  XML standard, which makes it the one to do first of the two.

#### ③ Vision beyond fiducials

- **They:** fiducial alignment, **bad-mark** detection (skip a marked-bad board or panel
  instance), on-the-fly component alignment, component presence/polarity/offset inspection,
  nozzle-condition checks.
- **We:** `smt_planner::fiducial`, `smt_vision::nine_point`, a `ShapeMatcher` **trait** — and
  ⚠ **Halcon is unbound**: `smt-vision/src/ffi.rs` still `compile_error!`s, because its
  headers are not here. The MVS camera binding landed; the matcher behind it did not.
- **Gap:** Halcon headers (owner action, same as the MVS ones), then bad-mark — which is cheap
  once a matcher exists and which `smt_job::panel` is already shaped for.
- ⚠ On-the-fly alignment is a *motion* feature as much as a vision one and should not be
  attempted before item ① and a measured scale.

#### ④ IPC-HERMES-9852 — line integration

- **They:** every current machine speaks it. TCP, one server per lane on the downstream side
  (recommended port `50100 + lane`), a connection to both the upstream and downstream
  neighbour, carrying board ID, barcode, product type and conveyor speed.
- **We:** the **electrical SMEMA-style** handshake in `conveyor.rs` — which is exactly what
  Hermes was written to replace.
- **Gap:** the protocol. ✓ It is publicly specified and is TCP + XML/JSON over a documented
  port, so it is one of the most tractable items here, and `conveyor.rs` already has the state
  machine it would drive.
- ⚠ Worth doing only if this machine actually sits in a line with Hermes-speaking neighbours.
  **That is a question for the owner, not an assumption** — on a standalone machine it buys
  nothing.

#### ⑤ Reel/lot traceability and barcode-verified setup

- **They:** which reel and lot went into which board position; barcode-verified feeder setup
  that refuses a wrong reel before a run starts.
- **We:** `MaterialLedger` tracks *quantity* per lane; `evidence.rs` records the placement.
  The two are not joined, so no record says *which reel* a part came from.
- **Gap:** a lot/reel identity on `LaneStock`, carried into `PlacementProvenanceRecord`; then
  setup verification. ⚠ The second half needs a barcode scanner this machine does not have.

#### ⑥ OEE, maintenance counters, SPC

- **They:** OEE dashboards, trend/SPC on placement offsets, nozzle and feeder pick counters
  with service intervals, remote diagnostics.
- **We:** `smt_supervisor::statistics` (yield, worst fault, worst feeder, worst nozzle,
  problem designators) and IPC-9850 throughput. ⚠ The console shows them; nothing accumulates
  across runs, because nothing has run.
- **Gap:** persistence across runs, then OEE and per-nozzle/per-feeder service counters.
- **Why last:** these measure production. There is no production yet, and a dashboard of
  zeroes is how a project convinces itself it is further along than it is.

#### ⑦ IPC-CFX (IPC-2591) — factory messaging

- **They:** CFX over AMQP for factory-level data.
- **We:** nothing.
- ⚠ **Lowest priority, and deliberately.** CFX is for a factory that already has a broker and
  consumers. Doing it here before ⑥ exists would mean publishing a message bus full of the
  zeroes from ⑥.

### 2.3 Two things I am not proposing, and why

- **Replacing the optimiser with an ML approach.** The cost model in ① is not yet written; a
  learned policy with no measured baseline and no measured pulse scale cannot be evaluated,
  only believed.
- **A nozzle changer.** `stations.rs` carries the positions and they are `NotTaught`. This is
  hardware the machine either has or does not, and `CLAUDE.md` is explicit that hardware
  proposals go to the owner rather than into a plan.

---

## What I need from the owner

Three asks, in order of how much they unblock:

1. **The nine items in Part 1** — above all the ruler measurement. Nothing in Part 2 is worth
   more than these.
2. **The Halcon headers** (`HalconC.h` and its library), which unblock ③ the same way
   `MvCameraControl.h` unblocked the camera and `zmotion.h` unblocked the motion.
3. **One answer:** does this machine sit in a line with other machines that hand boards to it
   automatically, or does it stand alone? That decides whether ④ is worth building at all.

---

## Sources

- [Fuji Nexim](https://smt.fuji.co.jp/en/product/nexim)
- [ASM SIPLACE SX / SIPLACE Pro](https://smt.asmpt.com/en/products/placement-solutions/siplace-sx/)
- [VayoPro-SMT Expert programming software](https://www.vayoinfo.com/products/smt-expert/)
- [IPC-HERMES-9852 v1.6 (2024)](https://www.the-hermes-standard.info/wp-content/uploads/IPC-HERMES-9852-Version-1.6-HERMES-SITE.pdf)
- [IPC-HERMES-9852 best practices](https://www.the-hermes-standard.info/wp-content/uploads/IPC-HERMES-9852-Best-Practices.pdf)
- [The Hermes Standard becomes IPC-HERMES-9852 (I-Connect007)](https://iconnect007.com/article/112314/the-hermes-standard-becomes-ipchermes9852/112317/smt)
- [SMEMA (background on what Hermes replaces)](https://en.wikipedia.org/wiki/SMEMA)

⚠⚠ Safety is unchanged by anything in this document. `SafetyResidual::AS_BUILT` remains
single-channel safety wiring, no external device monitoring, no guard interlock, and **the
E-stop needs a person**. ⚠ Note that items ① and ③ make the machine *faster* and give it more
authority over where a part goes — on a machine with no racking detection and no enforced
hardware travel limit. Neither should be enabled on real motion before items 1–4 of Part 1.
