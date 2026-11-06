# Head backend selection and head-PLC host integration (design)

This design was recorded docs-first on 2026-11-02 by the `docs/SAFETY-RESIDUALS.md` entry headed
"2026-11-02 (design, software only, nothing fitted) — head backend selection and head-PLC host integration: the design is recorded before its code, a software stop reports an outcome per controller, and fitting stays NO-GO".
It is a design: nothing in it is fitted, and nothing in it is implemented yet beyond the gate file and its pin test. [Superseded in place by the status notes of steps S1 to S6 in section 10: the per-leg outcome (S4), the stop leg (S5) and its wiring under `plc-sim` and `plc-bench` (S6) are in the tree.]
[Superseded in place again 2026-11-05 (combined review, docs group, item r1-79): the status notes in section 10 now run to step S15, and the dated corrections of the combined review fixes of 2026-11-05 sit in place beside the text they correct. The software of steps S1 to S15 is in the tree, and it is software only: nothing is fitted, the head PLC is not usable on the machine, and the verdict stays NO-GO (G0 to G8 open). `vendor-udp` is still the default, and its frames, their order and their timing are unchanged.]
Besides that entry, step S0 (§10) writes only this document, the amendments to `docs/HEAD-PLC.md`, one-line notes
under rules H3 and H12 in `head-plc/INTERFACE.md` §4.8, `docs/HEAD-PLC-GATE.json` and its pin test
`scripts/test_head_backend_resolve.ps1`.
`vendor-udp` stays the default. Fitting the head PLC to the machine stays NO-GO until G0 to G8 pass. §0.5 says how the
design was chosen and reviewed.

**Anchors.** Every line number below was verified against the worktree. `webui-server.ps1` (11969 lines),
`cycle.ps1` (3820), `webui/index.html` (14978) and `webui/operator-console.html` were read at `f7b2a09`; they are
unchanged at `2ce7b0b`, which is the current HEAD of `claude/project-thread-79uqon`. Files under `head-plc/` change
often, so this document names them by **symbol**, not by line. The exceptions are `head-plc/INTERFACE.md` section
numbers and a few quoted contract lines, which were re-read at `2ce7b0b`. Line numbers refer to commit `2ce7b0b` and
drift as the files change; the function name is the stable reference.

[Superseded in place 2026-11-05 (combined review, docs group, item r1-79): `2ce7b0b` is not the current HEAD, and the anchors in this document are the S0 values and are **not maintained**. They are still good for finding a site and wrong for finding a line. Measured at commit `433f521`, the tip before the document changes of the group "docs": `webui-server.ps1` has 14143 lines (11969 at `f7b2a09`, 13792 at `8b3e813`, the commit the combined review read), `cycle.ps1` 3996 (3820 at `f7b2a09`), `webui/index.html` 15604 (14978) and `webui/operator-console.html` 905. The function name is the stable reference. Nothing was renumbered, and no line number in an older section was updated.]

**Status.** This is a design. Nothing in it is fitted, and nothing in it is a safety function.

- ⚠ **Fitting the head PLC to the machine is NO-GO until G0 to G8 pass** (`docs/HEAD-PLC.md` §1.2).
- `vendor-udp` stays the default, and every vendor test stays green and byte-identical.
- ⚠ The host integration described here is **software to be written now and tested offline and on the bench**. That
  differs from `docs/HEAD-PLC.md` §10.5 ("Host integration (4.6) starts only after G5 and G6"). Step S0 amends that
  line docs-first and records why (§10, S0). Nothing in this design makes the PLC path usable on the machine before the gate
  says GO, except the stop-only `plc-t13` mode inside a committed T13 window of at most 120 minutes (§1.4): STOP_REQ on
  #3, read-only polls on #1, and no queued head write, heartbeat, ARM or gantry motion. T13, and so G6, needs it.

---

## Standing residuals (restated, not softened)

Every safety-relevant path this design touches keeps this block in its comment. This design closes none of them unless
a line says so explicitly.

1. ⚠ **The E-stop is single-channel and needs a person.** It is installed and cuts the motor power path. Nothing stops
   this machine automatically except software that may itself have failed.
   - Its state is mapped to **no controller input** (`webui-server.ps1:60-62`), so a press cannot be recorded.
   - `STOP_CAUSE` (D105) has **no E-stop value**.
2. ⚠ **No external device monitoring (EDM).**
3. ⚠ **No guard interlock.**
4. ⚠ **No controller or drive enforces a travel limit.** The gantry's soft limits live only in this server, nothing
   reads the ZMC's inputs, and the head PLC's Z limits (CFG_Z_LIMIT_LO..0, where the host writes CFG_Z_LIMIT_LO =
   -round(z × `plc.z_pulses_per_mm`) with z at most 42 mm, §1.1; regmap's default of -4200 assumes the vendor's 100
   pulses/mm, which is not inherited) apply only to commands that carry a valid count.
5. ⚠ **Y1/Y2 racking is undetected** on every topology described in this repo.
6. ⚠ **The vendor boards acknowledge nothing.** "Sent" means "left this PC".
7. ⚠ **The effect of 106r on a Z lift is unproven.** 106r still goes to the gantry board under `plc`, and its warning
   stays word for word in every stop text (§6.2, §8.3).
8. ⚠ **Nothing models a stop accepted by two of three controllers.**
   - This design closes that gap **in code** (§6) once steps S4 and S6 land: per-leg outcomes and an `acknowledged`
     count.
   - It does not close it physically. An acknowledged leg means the PLC read back its stop latch, or the ZMC returned
     0 for `RAPIDSTOP(2)` and `WDOG=0`. It is not a measurement that anything stopped.

The SAFETY-RESIDUALS entry (§11.3) adds these residuals specific to the head PLC:

9. ⚠ The PLC's Z and R positions are **commanded counts**, not measurements: the axes are open loop, with no encoder.
   - `Z_HOME_RAW` (D123) has unknown polarity and is not used.
   - Pulses after an abort are clone-dependent. Whether a train runs on after an abort is UNKNOWN until T8 and T15, so
     the host assumes it can (the build's own record puts it at up to 5 s with the guessed ramp range). In the
     best-estimate build, a move requested while the channel's hardware busy flag is still ON is refused with reason 4,
     which latches a PULSE_ENGINE fault and a stop.
10. ⚠ Whether the E-stop cuts the head driver supply mid-move is **G0(a)** (what the E-stop removes on the head), and
    whether unpowered Z carriages fall is **G0(b)** (`docs/HEAD-PLC.md` §1.2). Either would leave `COUNT_VALID` set on
    a count that is wrong, **including on axes that were idle**. Both are unproven.
    - Until G0(a) and G0(b) have both been answered by measurement, and for as long as either answer is yes, every
      axis alarm, Y2 unlink, ZMC loss, ZMC not answering or ZMC program restart marks **every fitted Z** suspect,
      whatever `gantry.zmc_lost_stops` says (§4.5).
    - The server sees these events only where it checks for them: a ZMC loss and a ZMC that stops answering whatever
      the flag says, but only while the machine is armed, has a datum set or has the gantry enabled
      (`webui-server.ps1:9528-9532`), or when a route runs Sync-Hardware-State; an axis alarm or a Y2 unlink only while
      the gantry is enabled (`webui-server.ps1:9217-9218`); and a ZMC program restart only while a datum is set or
      while armed with `gantry.zmc_lost_stops` true (`webui-server.ps1:9343`). With the flag false and no datum (a ZMC
      loss or a ZMC that stops answering clears the datum when the gantry was enabled), a restart marks nothing, and an
      event that is not seen marks nothing.
    - That is a proxy. An E-stop press itself is recorded nowhere.
11. ⚠ The PLC's interlocks are inside an uncertified device that depends on the ladder, the scan and the pulse engine.
    **They are not a safety function.**
12. ⚠ Axes 4 and 6 (Z5, Z7) are refused under bench rule R8 until T15-14 resolves the COM2 collision. Under `plc`,
    nozzles 5 and 7 are **parked**: they get no motion, no SET_COUNT and no place in a plan. The gantry relies on an
    operator's look at each Reset that they are at their top stop (§3.4, §12.17).
13. ⚠ Under `plc`, **no home sensor confirms a nozzle's top**. "Up" is either a commanded count of 0 or an operator's
    declaration. The vendor head reset confirmed each nozzle by its sensor report (z1..zN). Removing that check is
    hamed's decision (§12.15).

Carried unchanged from `docs/SAFETY-RESIDUALS.md` (residual block of the 2026-11-02 design entry); this design closes
none of them:

- ⚠ `UnverifiedRotationFeedback` stays active; it concerns the R axes whose motors were just swapped.
- ⚠ The head leg of every software stop reaches no device today: the vendor head board burned on 2026-10-29 and the
  PLC is not fitted.
- ⚠ What the E-stop removes on the head (driver supply, valve supply, pump, a held part) is unrecorded. Output state
  at STOP is unknown. The burn cause is unknown.
- ⚠ The PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are
  unauthenticated.
- ⚠ The hold-or-drop decision (§12.1) and the stop and E-stop arrangement for the head are open owner decisions. The
  arrangement's software half is §12.16. Its hardware half (outstanding decision 2 of the 2026-11-01 entry, whose only
  recorded option is the existing E-stop contact in series with the coil of a contactor that cuts the head driver
  supply, `docs/HEAD-PLC.md` §3.7) stays open and is not decided by §12.16, and §12.16 alone does not meet G7's second
  clause.
- ⚠ A stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per
  command, not per link.

---

## 0. Decisions taken and why

### 0.1 Base architecture: C

| Lens (weight) | Why C over A and B |
|---|---|
| Safety (highest) | The stop leg is on its own pre-opened connection inside the server process. The 8081 door uses it without Add-Type and without the stop core's lock. HOST_HB comes from a separate process, and it beats only while the server's **main thread** keeps renewing a lease. The lease goes out from the tick and from every wait that serves the stop (§7.1). A frozen main thread therefore stops the beat, and the PLC's watchdog is designed to abort when the beat stops, so a hung PowerShell process is designed not to keep the head armed; that holds only if the PLC's watchdog works as `head-plc/INTERFACE.md` §5.2 says, which is unproven until G6 (residual 11). |
| Testability | The link logic is Python, so it reuses `plc_link.py` and its tests unchanged. CI runs it against `mock_plc.serve` on loopback with no setup step. The PS side is a thin client that tests can fake line by line. |
| Fit | No change to the main thread's ZMC rule (zmotion.dll is called from the main thread only). PS 5.1 code stays small. The server starts and supervises the sidecar, so the launcher needs only one match added. |

C's shape is kept:

- **Sidecar.** `head_link_service.py` at the repo root holds connections #1 `main` and #2 `hb`.
- **Stop leg.** A C# 5 static `SmtHeadPlc.V1.HeadPlcStopLeg` in the server holds connection #3 `stop`.

### 0.2 Grafts

| From | Idea | Where it lands |
|---|---|---|
| A | One-button Reset raises every nozzle with a **valid** count by `MOVE_ABS 0` (auto-raise). | §4.3 |
| A | A heartbeat **session cap**, which reduces the cyclic-write exposure under R7. It applies in **`plc-bench` only**. | §7.4 |
| B | Passive `server.main_gap` measurement, running **now** under `vendor-udp`. It measures the gap between **lease points**, not between ticks. It changes no behaviour, and its data sets the lease and watchdog numbers. | §7.2, step S1 |
| B | A gate file with named modes. B's gate made T13 impossible, so a time-boxed `t13` mode is added. | §1.4 |
| B | A legs object on **both** backends, so the vendor stop also reports per leg. | §6 |

### 0.3 Major flaws the reviews raised, and their fixes

| Flaw (source) | Fix |
|---|---|
| C put the ZMC on 192.168.1.0/24. It is `$ZmcIp = 192.168.0.11` (`webui-server.ps1:1-10`). | The refused subnets are **derived** from `$ZmcIp`, `$GantryIp` and `$HeadIp` (three /24s). A NIC on any of them counts as machine evidence (§1.5). |
| C's PLC stop text began `SOFTWARE STOP: `, which `index.html:3435` (`/^SOFTWARE STOP: /`) renders as vendor Persian about 106r. | The prefix is `SOFTWARE STOP (head PLC): `. It has its own `REFUSAL_FA` entry, placed **before** :3435, which is built from the legs and keeps the vendor's E-stop and 106r sentence word for word. A test proves that :3435 does not match it (§8.3). |
| C cited `Invoke-HeadInit` at 1955. | It is at **:1937**. |
| C cited `scripts/test-leds.ps1`. | The file is at the **repo root**. |
| C named `ZAux_Execute`. | The DllImports are `ZMC_OpenEth`, `ZMC_Execute`, `ZMC_Close` (`:671-678`). |
| C used a fake rc of -9001, which Invoke-GantryMoveCommand (`:7017-7023`) would show as "ZMC refused MOVE (rc -9001)". | A distinct marker `zmcLast.refused = 'gantry_token'` with `rc = $null`. Invoke-GantryMoveCommand and **every raw MOVE site** check it first (§5.1). |
| C derived the ZMC leg's ACK from `?IDLE` reads made on the stop path. | The verdict comes **only** from the return codes of `RAPIDSTOP(2)` and `WDOG=0`. They are captured additively in Disable-Drives (`:2579-2599`) and Send-StopRapid (`:8518`), following the Invoke-StartRestState precedent (`:2667/2670`). No new ZMC call is added to the stop path. |
| New unguarded calls into a new file break tests that load `webui-server.ps1` alone (test_motion_primitives :71-79, test_stop_during_homing) or a fixed function list (test_safe_state_output :41-59). | **Isolation rule** (§9.4): every new call from existing code sits behind an inline backend test, or behind a function-drive guard plus try/catch. Helpers the vendor path needs live in `webui-server.ps1`. A new test loads `webui-server.ps1` alone under `$ErrorActionPreference='Stop'`. |
| Sidecar orphans. The launcher force-kills the server (Stop-Ours, `Launch-SMT-Studio.ps1:357-378`). | The server starts the sidecar by its **absolute, quoted path** (`"<root>\head_link_service.py"`), so Stop-Ours's `*$root*` and `*\head_link_service.py*` tests both match (§2.2). The sidecar gets `--parent-pid` and writes STOP_REQ once on parent death while armed. As an orphan it exits after 5 s with no HELLO or lease. Sockets linger 0. The server supervises restarts, and the operator has a Reconnect action (§2.6). |
| C's 20 ms synchronous REQ→QUEUED wait breaks the executor's 5 ms step budget (`cycle.ps1:1129`). | Submit is **non-blocking** and returns a SUBMITTED ticket. The cycle checks tickets on later steps, and its token operations never wait either (§5.1). Routes use a bounded wait that serves the stop and renews the lease (§2.4). |
| HL1 as JSON costs `ConvertFrom-Json` time on PS 5.1. | HL1 is line-oriented ASCII `key=value` (§2.3). |
| Windows WSAECONNRESET 10054 on loopback UDP. | Loopback is TCP, so 10054 does not arise on HL1. The one loopback UDP path, the C# leg's mandatory `STOPPED` nudge, sets `SIO_UDP_CONNRESET` off inside a try and catches SocketException 10054 on every send (§2.3; the sidecar's receive-only socket needs no such guard, and has none, item 44). |
| Absolute time bounds asserted in CI. | CI asserts **order**. Absolute bounds live in `test_head_plc_machine.ps1` (Windows only, not in CI) and in T13 (§9). |
| No mutation step. | A mutation-kill in `test_head_arb_model.py`, plus a PS mutation harness whose mutants must parse and fail on a Check, not on an exception (§9.5). |
| Weak Reset UX: C allowed only manual 2 mm raises. | A's auto-raise, a bounded assisted raise for aborted nozzles (off until T8 measures run-on), and a single named tick for the rest. The dialog shows the last stop's legs and STOP_EPOCH (§4.3). |
| No host cap on up moves with an unknown count. The PLC accepts `MOVE_REL` delta>0 with no limit check. | `plc.z_unknown_raise_max_mm` (default 2) is enforced in Move-NozzleZPlc. The assisted raise is bounded by `abs(max(S,T))` minus a measured run-on margin (§4.4). |
| B's gate blocked T13 and therefore G6. | A `t13` mode behind a committed, time-boxed `t13_window`. It allows the ZMC and machine evidence, but no queued head write, no HOST_HB and no ARM. Only STOP_REQ is written, and the gantry token is always refused (§1.4). |

### 0.4 Gaps all three designs missed, filled here

- **Reason 4 BUSY and run-on (added to the best-estimate build at 2ce7b0b).**
  - A move on an axis whose pulse train still runs latches a PULSE_ENGINE fault and a stop.
  - The contract cannot show run-on (D119 clears at the abort), so the sidecar holds moves on aborted axes for a
    bounded time (§3.4).
- **R8 (Y4, Y6).** Under `plc`, nozzles 5 and 7 are parked until T15-14. Bits 4 and 6 are masked out of every
  multi-axis command, because the build itself does not refuse a move on them (`head-plc/INTERFACE.md` §7.2, the R8
  paragraph) (§3.4).
- **8 versus 12** is enumerated site by site (§8.2). The PLC has Z1..Z8, R1..R8 and 8 valve bits.
- **The lamp.** `camera_service.py:522` sends `1025q/k` to `HEAD_IP:HEAD_PORT` (:60-61) on its own. The page switches
  the lamp on automatically at four places (`index.html` 7352, 7515, 11825, 11863). Both are handled (§3.6).
- **The vendor X/Y parameter frames.** `/api/gantry-board/init` (`:11146`) sends them, which is the rewiring hazard.
  Under `plc` the route goes under the gantry token, and it is refused while a ZMC is connected (§5.1).
- **Lock-Gantry's `CONNECT(ratio, 1)`** (`:2553`) is a gear link, not a positioning move. It is deliberately **not**
  under the gantry backstop. Arm (`Enable-Drives` :2517), the stop core's relink (`Disable-Drives` :2595),
  Sync-Hardware-State (:9370), Try-ConnectZmc (:707) and Set-GantryCounters (:7494) all call it, and Lock-Gantry
  already refuses while `?IDLE(1) ≠ -1` (:2550). Putting it under the token deadlocked Reset and reached into the stop
  core (§5.1).
- **E-stop counts.** A proxy marks every fitted Z suspect on any event that suggests the motor power went (axis alarm,
  Y2 unlinked, ZMC lost, ZMC not answering, ZMC program restarted), keyed on the event itself and not on a safe state,
  so it fires whatever `gantry.zmc_lost_stops` says on every such event the server detects; a ZMC loss or a ZMC that
  stops answering is detected only while the machine is armed, has a datum set or has the gantry enabled, or when a
  route runs Sync-Hardware-State; an axis alarm or a Y2 unlink only while the gantry is enabled; and a ZMC program
  restart only while a datum is set or while armed with the flag true (§4.5).
- **The Rust console.** `smt-link/src/udp.rs:1035` sends `SOFT_STOP_BOTH_BOARDS = "106r"` to head port 2000. Under
  `plc` that is a stop to a burned board. It is recorded as a residual, and step S15 adds a backend check.
  *(Written in place by step S15, `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S15): the console's `POST /api/stop` reads `head-backend.json` after it has sent the gantry frames. When the file says a PLC backend (`head.backend` begins `plc-`) it does not send the head `106r`, and its line says that the head was not stopped and that the console has no stop for the head PLC (pending decision 16). A file that is present and not understood leaves the head `106r` sent, as before. The console's other routes to the head (`reset`, `parameters`, `z_zero`, raw to the head) are not changed by S15.)*
- **pwsh 7 cannot catch C# 6 features.** Roslyn compiles them and PS 5.1's csc does not. A static guard covers this,
  and a windows-latest PS 5.1 job is proposed (§9.6).
- **The waits that serve the stop never ran the tick.** Homing (30 s), park (30 s), the bottom camera (20 s), the
  pre-move raise (30 s) and the route ticket waits would have let the lease lapse and the PLC watchdog trip mid-Reset.
  Step-HeadPlcLink renews the lease and drains HL1 from inside those waits (§2.4, §7.1).

### 0.5 Review history

The design was drafted as three candidate architectures:

- **A**, PowerShell-native;
- **B**, a Python sidecar;
- **C**, a hybrid with a direct stop leg in the server.

Three reviews judged the candidates, one per lens: safety (highest weight), testability and fit. C was chosen, with the
grafts of §0.2. §0.3 lists the major flaws those reviews raised, and §0.4 the gaps all three candidates missed.

A further review then checked the chosen design against the worktree at `2ce7b0b` and raised 34 defects. All 34 are
fixed in the sections above and below. Appendix A gives the evidence, and the five fixes whose form differs from the
reviewer's wording.

A second pass over those fixes re-verified each one against the code, and corrected what the first round of fixes had
left wrong or open:

- Try-ConnectZmc has **four** callers, not three: Invoke-Supervision also calls it directly at :9530 (§1.2, §9.3).
- test_supervision's pin is textual and per function, so the design now says which list each new name joins. A stop
  served by Step-HeadPlcLink inside a homing wait (Wait-IdleServingStop) is no longer worded as the operator's (§2.4).
- The door snippet used an undefined `$ms`. Invoke-SoftwareStop files any entry whose `ok` is not `$false` under
  `frames_sent` (:7723), so a not-applicable entry with `ok = $null` would have been reported as a head frame **sent**.
  It now goes to a list of its own (§3.1, §6.2).
- Where the PLC branches sit is now stated. The PLC arm runs first in Invoke-Arm, before it releases the feeder and
  door halts and sets `armed` (:2700-2703), so a refused PLC arm releases nothing. The Reset route then reads that
  refusal before its "Reset armed the machine but the gantry is not live" (:10400-10404), which would have been false.
  Invoke-HeadInit's PLC branch sits after its rx check, which test_board_reports (13) pins (§4.2).
- A STOP served inside the arm sequence's waits now ends the sequence with nothing armed (§4.2).
- The ARM button no longer clears a PULSE_ENGINE FAULT. Only the Reset, whose dialog shows the fault, clears it, as
  reset≠fault-clear requires (§4.2).
- When only the gantry half of an arm fails, the head PLC now stays armed, as Invoke-Arm's own comment has it for the
  vendor head (:2713-2716, "the head, the feeders and the conveyor stay armed by design"). The first round of fixes had
  disarmed the PLC there (§4.2).
- How the Reset dialog's ticks, the R8 look and the restart confirmation reach the server is now stated (§4.3).
- The assisted-raise bound `≤ 0 - margin` assumed no overshoot past the move's end, which is exactly what the margin
  measures. The arithmetic now includes it (§4.4).
- "The generation moves first" is send order on two different sockets, not receipt order at the sidecar, and that limit
  is now stated. The keeper's reply reads could delay a coalesced fire; they now poll in short slices (§6.3).
- Two other Persian stop texts (`index.html` :3433, :3434) say the stop went to the **head board**. Under `plc` each
  gets a variant (§8.3).
- machine_sim replaces Send-Head-Udp (its :968), runs on a model clock and watches only its own head model, so it
  cannot see the mock PLC's Z. What it can and cannot prove under `plc` is now stated (§1.4, §10).

Step S0 was then reviewed against the repository at `2ce7b0b` before commit, in several rounds, and their findings were
corrected in place in this document. The substantive changes include the BUSY check and the abort hold (§3.4), and
the hold's effect on the assisted raise (§3.4, §4.2); the WRITING ticket state (§2.4); HeadLink's `open()` override
(§2.1, §2.7, §11.1); the config write outside QueuedWriter (§2.4, §4.2); CAPS without an axis count (§2.7, §8.2); the
PULSE_ENGINE reason not read by the host (§2.8, §4.2, §8.1); G0(a) beside G0(b), and where the server sees the
E-stop proxy's events (residual 10, §0.4, §4.5); the second H12 deviation (§2.1) and the parent-death reasoning
(§7.3); the departure from rule H3 (§7.1); the reason for not synthesising the vendor head reports (§4.2); the
simulated-ZMC marker for machine evidence (§1.4, §1.5, §5.2); the plan check in Test-RunPlanAgainst (§8.1, §8.2); the
nozzle grids' source (§8.2, row 10); the third ZMC-loss text, :3432 (§8.3); the homing texts of Exit-HomeSensor and
Invoke-GantryHome (§2.4); the lamp's `both` target (§3.6); the /api/moveto token (§5.1); the z-home route (§4.2); G1
(§11.2); decision 16's scope (§12.16); the end of a T13 window, which latches `refused` (§1.4); the restart SEQ on
the `UNRESOLVED` line (§2.3, §4.2), and how that SEQ clears, which is open (§11.1); the unconfirmed command's
confirmation (§4.3); and H15 recorded as not met (§5.3, §12.16). This list is not complete; the full record is in
the review report of this step, not in the tree.

---

## 1. Backend selection

### 1.1 The file

`head-backend.json` sits **beside `machine-state.json`** (`$stateFile`, `webui-server.ps1:27`), like `feeders.json` and
`cycle.json` (:37-40).

- It is per machine and gitignored (`.gitignore` gains `/head-backend.json` in S3).
- A committed `head-backend.example.json` at the repo root (step S3) documents every key.
- A missing file means `vendor-udp`, ~~with no change in behaviour~~ [Corrected in place 2026-11-05 (combined review, docs group, item r1-83; record only): with **the same frames, in the same order, at the same timing, plus the additional records that the vendor path now makes** and that section 6.4 and the status lines of S1 and S4 list. As far as they were read in the code for this correction: the `stop.legs` journal row after each `safe_state`, and `legs` in `safe_state.data` (S4); the `STOP legs:` line on the server console, and `legs` and `head_seq` in the last stop's record; the `legs:` line in the 202 answer of the second stop door; the `server.main_gap` journal row, once for each minute in which a gap was noted (S1); the `stop_legs` and `head_backend` fields of `/api/status` and the `head_backend` field of `/api/machine`; the `head_backend` and `homed_basis` keys of the `head.reset` row (`homed_basis` is `sensor` under `vendor-udp`; added by the combined review fixes of the group "server"); the launcher's read of `/api/status` (up to 3 s) before it stops the server, for the `stop_legs` of `launcher.session_end`; and the journal classifier version (24 in the tree the review read, 25 after the group "server"). **That list is not claimed to be complete,** and no vendor-path test pins the full set of added records and fields, so a later step can add one without a test noticing; such a test is not written and is an open item.] [Corrected in place 2026-11-06 (regression review fixes: docs, rank 8): the list above is shorter than the vendor-visible changes of the first chain that are not frames. It does not name: the `follows_stop` field of the `safe_state` row (true only inside a numbered request that already took a software stop); the page's `journalIsStop()`, which no longer counts the kind `stop.legs` as a stop; the lamp latch of `camera_service.py` (the first reading of the file AND the reading now); or the strict reading of `head-backend.json` (the paragraph on the readers of the file in section 1.2), which for a file that `ConvertFrom-Json` accepted and the strict reader does not makes the backend resolve `refused`. The `stop_legs` key in the answer to `POST /api/stop` is named above only as a field of `/api/status`: the stop's own answer carries it too, under `vendor-udp` as under a PLC backend. What the golden replay pins is frames, their order and timing, and the vendor wire text are unchanged (the golden replay pins those, for the cases it runs), not these.]

```json
{
  "schema": 1,
  "head": { "backend": "vendor-udp" },
  "plc": {
    "host": "127.0.0.1", "port": 502,
    "z_pulses_per_mm": null, "r_pulses_per_deg": null,
    "z_max_down_mm": null,
    "z_unknown_raise_max_mm": 2,
    "abort_run_on_max_mm": null,
    "abort_hold_ms": 5000,
    "gantry_settle_ms": 150,
    "lease_timeout_ms": 1500,
    "valve_policy_on_stop": "hold",
    "bench_session": null,
    "bench_session_cap_min": 30,
    "motion": { "z_speed": 1000, "z_accel": 20000, "r_speed": 5900, "r_accel": 118000 }
  },
  "link": { "python": "C:\\Python314\\python.exe" }
}
```

[Corrected in place 2026-11-05 (combined review, docs group, item g1-40): this block used to carry `"mode": "sim",` as the first key of `plc`. The resolver's key list for `plc` (`$script:HeadPlcKeys` in `headplc.ps1`) has no `mode`, so a file built from the block that named a PLC backend resolved `refused` ("plc has an unknown key 'mode'") and latched the backend until the server was restarted. The line is removed from the block above. The backend is chosen by `head.backend` alone (`vendor-udp`, `plc-sim`, `plc-bench`, `plc-t13`; `plc-machine` resolves `refused`, section 1.2), and the committed `head-backend.example.json` never carried the key.]

How the keys are used:

- **`plc.z_pulses_per_mm` and `plc.r_pulses_per_deg` default to `null`.** A null scale refuses every PLC motion with
  code `head_scale_unset`, and a null `plc.z_pulses_per_mm` also refuses the PLC arm sequence (§4.2, step 1).
  - The vendor's 100 pulses/mm (`$headCfg.z_pulses_per_mm`, :2990-2999) and 17.778 steps/deg (`cycle.ps1:1129`,
    `Move-NozzleR` :7265) describe the **vendor** board's drivers.
  - They are not inherited: inheriting them would be a fabricated calibration.
- **`CFG_Z_LIMIT_LO`** = `-round(z × plc.z_pulses_per_mm)`.
  - `z` is the **in-memory** `$headCfg.z_max_down_mm` (42, the owner's figure at :2993).
  - When `plc.z_max_down_mm` is set, `z` is the smaller of the two: the key can only narrow the bound.
  - The machine-state loader is **not changed**. It deliberately does not read `z_max_down_mm` back
    (`webui-server.ps1:3167-3169`): a stale 15 mm in `machine-state.json` would override the owner's 42 mm and refuse
    every feeder pick. The vendor Z bounds are therefore unchanged.
  - [Written in place by step S11d (`docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11d): the depth is `Get-HeadPlcZLimitDepth`'s answer, the in-memory `$headCfg.z_max_down_mm` or, when `plc.z_max_down_mm` is a positive number, the smaller of the two. A set value that is not a positive number refuses the arm with `head_scale_unset`, naming the key. The CFG line's `zlo` is still a duplicate of a host number, and no controller or drive enforces it. Tested in `scripts/test_head_plc_init.ps1`.]
  - [Added 2026-11-05 (combined review, item r1-52): the host now applies the vendor path's two Z bounds before it records or sends a Z move under the PLC. `New-HeadPlcZMoveOp` refuses a known-Z target deeper than the depth above, and one above the top, with the code `z_travel_limit` (renamed from the first-written `head_plc_limit`: a `head_plc_*` name needs a Persian text in the page and none is written yet, see the addendum in `docs/SAFETY-RESIDUALS.md`), and `Move-NozzleZPlc` hands it the depth. The PLC's own `LIMIT` (30) stays, and it is the same number again: a duplicate check, not an independent one. No controller or drive enforces a travel limit; this is host software.]
- **`plc.abort_run_on_max_mm`** is the measured run-on margin after an abort (T8). It defaults to `null`, and while it
  is null the assisted raise is not offered (§4.4).
- **`plc.abort_hold_ms`** (default 5000, the longest ramp time the 7.2 window admits) is how long the sidecar holds
  moves on an aborted axis after it observes a STOP_EPOCH advance (§3.4). T8 and T15 may shorten it.
- **`plc.bench_session_cap_min`** applies in `plc-bench` only (§7.4).
- **`plc.valve_policy_on_stop`** (step S14, added to this list in place) is the string `hold` or `drop`, and an absent key means `hold`. Anything else, including `null`, a number, a boolean or another case, makes a PLC backend resolve to `refused`. `drop` is accepted only when `gates.G3` of `docs/HEAD-PLC-GATE.json` is the exact string `pass` (pending decision 12), which the committed file does not say, so `drop` is refused on this machine in every mode (§6.6). The key is not read under `vendor-udp`.
- **Speeds and accelerations.** These are bench defaults. Each is clamped to `min(config, CAPS ceiling)`. The existing
  `z_factor` scales speed and acceleration **together**, so the 7.2 window time stays fixed (§3.2).

### 1.2 Where resolution lives, and what reads it

**Where.** An inline top-level statement in `webui-server.ps1`, immediately after `$stateFile` (:27).

- That is **before** the first `Try-ConnectZmc` call at :718, and long before the machine-state loader. Resolution
  needs neither: it reads only `head-backend.json`, `docs/HEAD-PLC-GATE.json` (and, only when its verdict is GO,
  `docs/SAFETY-RESIDUALS.md` to recompute the entry hash), the NIC list and the three IP constants defined at :1-10.
- `Resolve-HeadBackend` lives in a new **`headplc.ps1`**. It is dot-sourced at :21 behind `Test-Path`, beside
  `cycle.ps1`, so it is defined by :27.

```powershell
$script:headBackend = 'vendor-udp'
$script:headBackendWhy = 'no head-backend.json'
$hbFile = Join-Path (Split-Path $stateFile) 'head-backend.json'
if (Test-Path $hbFile) {
    if ($null -ne ${function:Resolve-HeadBackend}) {
        try { $hbRes = Resolve-HeadBackend $hbFile; $script:headBackend = $hbRes.backend; $script:headBackendWhy = $hbRes.why }
        catch { $script:headBackend = 'refused'; $script:headBackendWhy = 'resolver threw: ' + $_.Exception.Message }
    } else { $script:headBackend = 'refused'; $script:headBackendWhy = 'head-backend.json present but headplc.ps1 not loaded' }
}
```

- `$script:headBackend` takes one of five values: `vendor-udp`, `plc-sim`, `plc-bench`, `plc-t13`, `refused`.
  `plc-machine` exists in the code but resolves to `refused` while the gate says NO-GO.
- It is resolved **once**, at startup, and never re-resolved while the process runs. The only runtime changes are the
  latches to `refused`: on machine evidence in `plc-sim` and `plc-bench` (§1.5), and on the end of the T13 window in
  `plc-t13` (§1.4). A change takes a restart.
- **The ZMC in `plc-sim` and `plc-bench`.** `Try-ConnectZmc` (:691) itself returns `$false` and records
  `ZMC connection refused: head backend <mode> forbids a machine` when `$script:headBackend` is `plc-sim` or
  `plc-bench`. Putting the refusal inside the function covers all **four** callers: startup :718, Sync-Hardware-State
  :9287, the startup block at :9421, and Invoke-Supervision's own direct call at :9530 (besides the one it reaches
  through Sync-Hardware-State). `test_head_backend_resolve.ps1` drives each caller, and a static count of
  `Try-ConnectZmc` call sites fails if a fifth appears outside that list.

**Readers:**

- the Send-Head-Udp guard (§3.1), in the main runspace and, through `$stopSync.headBackend`, in the door's;
- every head call site's PLC branch;
- Get-HeadBoardProblem (:876), which dispatches to Get-HeadPlcProblem under `plc`;
- Try-ConnectZmc (:691), as above;
- Invoke-Arm (:2697);
- startup (:9414-9482), which prints `Head: PLC <mode> <host>` instead of `Head Controller: ${HeadIp}:2000`;
- `/api/status` and `/api/machine`, which carry a `head_backend` block;
- the page and `/console`;
- `camera_service.py`, ~~which reads the same file~~ [Corrected 2026-11-05 (item g1-40): it reads the same file only when `SMT_HEAD_BACKEND_FILE` is unset, see the paragraph below] (§3.6);
- the launcher, which reads it only through `/api/status` for `launcher.session_end`.

[Added in place 2026-11-05 (combined review, docs group, item g1-40): the list above names the readers of the **resolved value** (`$script:headBackend`); it is incomplete and partly wrong about the **file** `head-backend.json` itself. The readers of the file, and which of them read it again after the first read, are:
- **the resolver** (`Resolve-HeadBackend`, once, at start-up): the file beside `machine-state.json`. It is never run again; a changed file takes a restart.
- **`Get-HeadPlcAddress`, `Read-HeadPlcStopEndpoint` and `Read-HeadLinkConfig`** in `headplc.ps1` (the address the server shows, the stop leg's endpoint, the sidecar's settings). Under `plc-sim` and `plc-bench` they answer from the endpoint the resolver validated at start-up (`$script:headPlcEndpoint`) and read the file again only when none was kept (no resolver ran); `Get-HeadPlcAddress` reads it once for each path and keeps the answer, so a status poll does not read it again.
- **`camera_service.py`** (`head_backend_file()`) and **`test-leds.ps1`**: the file named by the environment variable `SMT_HEAD_BACKEND_FILE` when it is set, else `head-backend.json` beside the program. **The server never reads that variable** and `Launch-SMT-Studio.ps1` sets nothing, so these two read the server's file only while they sit in the server's folder with the variable unset. Which reader should win is the owner's call and is open (items r1-37 of the group "server", and r1-26 and g1-19 of the group "rust"). `camera_service.py` keeps its first answer for the life of the process and can later only turn "vendor" into "not vendor"; `test-leds.ps1` reads the file when it runs.
- **the Rust console** (`smt-link/src/head_backend.rs`): the same variable, else `head-backend.json` in the directory the console was started from, else in the workspace root it was built in. It reads the file at each STOP, on a helper thread, and waits for it for at most 250 ms (`docs/OPERATOR-CONSOLE.md`).
- **the launcher** reads no file: only `/api/status`, for `launcher.session_end`.]

[Added in place 2026-11-06 (regression review fixes: docs, ranks 26 and 27, record only; no code changed): two properties of the readers above that the list does not state.
- **The strict reader applies to a file that says `vendor-udp` too (rank 26).** `Test-HeadStrictObjectText` runs in `Read-HeadBackendRequest` before the mode is known. The only white space it allows between tokens is space, tab, line feed and carriage return, and it refuses a comment, a single-quoted string, a trailing comma, a number outside the JSON grammar, a bare word and a raw control character in a string. A `head-backend.json` that `ConvertFrom-Json` accepted before (the review reproduced a no-break space, a form feed or vertical tab used as white space, a comment, a trailing comma and a control character in a string under pwsh 7) is therefore latched `refused` and **is no longer vendor-udp**. This fails closed: a refused backend sends nothing to the head board. That includes the head leg of a software stop: `Send-Head-Udp` returns false for every backend but `vendor-udp`, so on such a machine a stop no longer sends `106r` to the head board (whose effect on a Z lift is unproven in any case), and nothing else moves the head from this PC either. A zero-length text gets "the text is empty" and a text of white space only "the object is not closed". It is deliberate (item g1-24). A `vendor-udp` file is to be plain, strict JSON. The lamp's reader in `camera_service.py` is as strict (Python's `json` module with `strict=True` refuses the same cases), and both are checked against one table, `scripts/fixtures/head_backend_samples.json` (114 samples, which already hold the no-break space, form feed, vertical tab, comment and trailing comma). Not done, and optional: naming the offending character and its offset in the refusal. [Updated 2026-11-06 (re-review of fix chain 2, group server, item 5): the table now holds 119 samples, not 114. Five were added for the ordinal-comparison class (a soft hyphen or a zero-width space inside `vendor-udp`, a soft hyphen inside an unknown top-level key, and, as guards, inside the keys `head` and `backend`), all `vendor: false`; the server, `camera_service.py` and `Get-LedHeadSkipReason` agree on them. The old words above stay as written.]
- **The lamp latches its first reading even when that reading failed (rank 27).** `HEAD_BACKEND_AT_START` takes the first answer of `read_head_backend_is_vendor()`, and that answer is `False` for any read error other than a missing file (a sharing violation, an antivirus lock, a half-written file). A transient failure at the start therefore leaves the head lamp off for the life of the process on a vendor machine (fail-dark; the server resolved the file once and is not affected). The design accepts it. The optional fix, to latch only a successful reading, is **not made**: it changes a fail direction, because the lamp could then turn vendor after a failed first read while the server, which read the file once at its own start, may be refused until it restarts. It is the owner's choice; recommended: keep fail-dark, and restart the camera service after the file is repaired.]

**Status, 2026-11-03 (step S3).** Written: `Resolve-HeadBackend` in `headplc.ps1` (dot-sourced beside `cycle.ps1`), the resolution block straight after `$stateFile`, and the refusal as the first statement of `Try-ConnectZmc`. The resolver takes its text as a parameter as well as a path, so its checks run without a file. Resolution runs at the top level before the first `Try-ConnectZmc` call. Not written in S3: the `head_backend` blocks of `/api/status` and `/api/machine`, the startup console line and the page (S3 row and S13).

**Status, 2026-11-03 (step S3b).** Written: the `head_backend` block of `/api/status`, with one field, `backend`, from `Get-HeadBackendStatus` in `headplc.ps1`, and the page's header chip that reads it (plain labels; §1.6). Not written: the `head_backend` block of `/api/machine` (S13) and the startup console line.

### 1.3 No auto-switch

- A PLC that is unreachable, mismatched or faulted **never** falls back to `vendor-udp`.
- A vendor failure never tries the PLC.
- A latched `refused` stays latched until the process restarts.
- A test pins all three.
- [Added 2026-11-05 (combined review, rust group, item r1-82; `docs/SAFETY-RESIDUALS.md`, "combined review fixes: rust"): the Rust console (`smt-link/src/head_backend.rs`) is a reader of `head-backend.json` beside the server and the lamp, and it applies a **looser** rule than they do. It reads `head.backend` and nothing else: no schema number, no top-level key check, no gate, no duplicate-name check. A file the server refuses can therefore read as `vendor-udp` or as unreadable in the console, and the console then sends the vendor head board `106r`; a name that begins `plc-` makes it send no head frame, even when the server would refuse the file. It decodes the bytes as the server does (byte order marks, item r1-14), reads at most 64 KiB, and gives the read 250 ms (item r1-27), after which the file reads as unreadable, which sends. It reads the file at the click, where the server reads it at boot (item g1-19), and it merges the files it finds in the places it looks: the path in `SMT_HEAD_BACKEND_FILE` alone, else the directory it was started from and the workspace root (item r1-26). **Awaiting the owner:** whether an unreadable file should still send the head `106r` (open item 3 of the S15 entry), whether the extra `106r` may always go to the vendor head address, and which source wins when the running server and the file disagree. None is decided; the console's behaviour on these is as step S15 left it.] [Corrected 2026-11-06 (re-review of fix chain 2, group rust, items 6 and 7; `docs/SAFETY-RESIDUALS.md`, "re-review of fix chain 2: fixes, rust"; the old words stay): **the console is stricter than the server as well as looser, in two places, and it reports a path it could not open without saying that a file is there.** (1) A string holding a lone surrogate `\u` escape (`"\ud800"`) and a document nested 128 levels or more (the top-level object counted as level 1) read as `Unreadable`, because `serde_json` with its defaults refuses both, while the server (pwsh 7.4.14) reads them: it resolved a `plc-sim` document with the escape, and documents nested to 127, 128, 129, 201 and 1001 levels, and refused 1101 as "not valid JSON". `camera_service.py` refuses nesting only beyond 1024 levels. The recursion limit of `serde_json` is **not** lifted: with it off (a hand-made mutant, not committed), a 64 KiB file of opening brackets overflowed the stack of the console's read thread, and the file the console reads may be up to 64 KiB. The reason of these two readings no longer says "not valid JSON" (it says that the file nests 128 levels deep or more, or holds a `\u` escape for half of a surrogate pair, and that the console does not read it); every other parse failure keeps its words. (2) `Unreadable` now means that the file was opened and the console cannot tell what it says. A path that could not be opened for a reason other than "not found" (tested: a name below a regular file, and a symbolic link loop; any other error of the open is mapped the same way in the code, and none other was run) reads as a fifth reading, `NotOpened`, and the line after a STOP names the path and says "could not be opened (<the OS error>)"; it does not say that the file is present, because none was seen. **The direction is unchanged for every one of these readings:** the head `106r` is sent to the vendor head address (a stricter console reads less as a PLC, never more), and the HTTP answer is the same. A directory at the path still reads `Unreadable` on unix (the open succeeds and the read fails), and `NotOpened` on Windows, where the open fails; no test here ran on Windows. The shared sample table is now read by `smt-link/tests/head_backend_samples.rs` (section 3.6). **Awaiting the owner, unchanged:** whether a reading the console cannot use should still send the head `106r` (open item 3 of the S15 entry), which is now the case for three readings (`Unreadable`, `NoAnswer`, `NotOpened`); and the English of the new lines.]
- [Corrected in place 2026-11-06 (regression review, rust group, ranks 9 and 10; `docs/SAFETY-RESIDUALS.md`, "regression review fixes: rust"): two sentences of the item above are imprecise, and the text above is kept. (a) "after which the file reads as unreadable" is true of the effect and not of the reading: a read that does not come back within the 250 ms (a path that stalls, a thread that could not be started, a thread that stopped without an answer) is now its own reading in the console, `NoAnswer`, because no file was seen and the console does not know whether one is there. It still sends the vendor head board `106r`, exactly as an unreadable file does, and its line no longer says that a file is present: it says that the head backend file could not be read in time, gives the cause, and names the places the console looks in. An unreadable file (one that is there and cannot be understood) keeps its own line. (b) "It decodes the bytes as the server does (byte order marks, item r1-14)" means exactly one mark: the server strips one and refuses a second, and so does the console now (the mark is stripped in one place only), so a file with two marks, in any of the five encodings, is an unreadable file and sends the head `106r`, even when the name inside it begins `plc-`. Between the first fix chain and this one the console read such a file by its name and dropped that frame. Neither change alters which frames are sent for the readings that were already sent, or the rule that drops the head frame (a positive reading of a `plc-` name). The owner's open questions in the item above are unchanged.]

### 1.4 The NO-GO gate and the modes

The gate file is **`docs/HEAD-PLC-GATE.json`**, committed:

```json
{ "schema": 1, "verdict": "NO-GO",
  "gates": { "G0": "open", "G1": "open", "G2": "open", "G3": "open", "G4": "open",
             "G5": "open", "G6": "open", "G7": "open", "G8": "open" },
  "t13_window": null, "bench_sessions": [], "r7_hb_ok": false, "residuals_sha256": null }
```

- `test_head_backend_resolve.ps1` pins `verdict = NO-GO` and every gate `open`. Changing either needs a commit carrying
  hamed's decision.
- **What the hash covers.** `residuals_sha256` is the SHA-256 of the **body of the SAFETY-RESIDUALS entry** that records
  the GO decision.
  - The body is the bytes strictly between the `head-plc-gate:begin` and `head-plc-gate:end` marker lines (HTML
    comments; the exact text is pinned in `scripts/test_head_backend_resolve.ps1`) in `docs/SAFETY-RESIDUALS.md`, read
    as UTF-8 with LF line endings.
  - A `GO` is honoured only if that hash equals `residuals_sha256`.
  - The test **recomputes** the hash from the file, so the value is a hash of a real document, not of a hex string
    in a marker. Editing the entry after the flip invalidates the GO.

| Mode | Allowed when | What it may do | What it never does |
|---|---|---|---|
| `plc-sim` | `plc.host` is `127.0.0.1` (a loopback IPv4 literal: `::1` is refused by the resolver since the combined review of 2026-11-05, item g1-23, because the sidecar's reader and the stop leg take an IPv4 literal only), and there is no machine evidence. | Everything, against `mock_plc_serve.py`. This is the CI and dev-PC mode. In CI tests, `scripts/sim/machine_sim.ps1`'s ZMC stand-in sits behind the real Zmc-Exec, so Z-down and the gantry token run end to end. Neither the stand-in's `$controllerConnected` nor its gantry position stream is machine evidence, because machine_sim also sets `$script:zmcSimulated` (§1.5, items 1 and 3). | Connect a real ZMC (Try-ConnectZmc refuses itself). Use any non-loopback address. On a dev PC with no stand-in, Z-down is refused with the existing `z_down_no_gantry_state` (:6495), which is honest. |
| `plc-bench` | `plc.host` is a literal IP outside the three refused /24s, `plc.bench_session` names an entry in the gate's `bench_sessions` (added by hamed, step S16), and there is no machine evidence. | The real PLC on the bench, with the machine absent: up moves, R, valves, the stop leg, the heartbeat and arming. Nothing of the machine, its head wiring, supply, drivers and motors included, is connected to it until Part A is done (R1) and G1 to G3 pass, and no head motor before G0; a bench driver or motor is connected only as card T14 allows, after G0 to G2 (`docs/HEAD-PLC.md` §1.2, §6.1 R1, §7 and card T14; the single rule of `head-plc/bench/BENCH-FA.md` is stricter and connects nothing of the machine until the gates pass). This mode cannot check that; the bench procedure carries it. | Connect a ZMC. Use any address on the ZMC, gantry or head /24. **Lower a Z from the server**: with no ZMC, Z-down is refused (`z_down_no_gantry_state`). A Z-down at the bench goes through `head-plc/tools/plc_bench.py` only (§12.18). |
| `plc-t13` | `plc.host` is a literal IP outside the three refused /24s (as for `plc-bench`), and `t13_window = {from, to (UTC), operator, max_minutes ≤ 120}` is committed, and now lies inside it (checked at startup and again on every tick; see below the table). A T13 window puts the board on the machine PC's network beside the live ZMC and gantry board. `docs/HEAD-PLC.md` §7 connects nothing of the machine to the board until Part A (R1) is done and G1 to G3 have passed, and the single rule of `head-plc/bench/BENCH-FA.md` connects nothing of the machine, naming the machine computer and the machine network among it, until the gates (G0 to G8) have passed, with no exception; T13 cannot wait for all of them, because G6 needs T13. Rule R4 of `docs/HEAD-PLC.md` §6.1 (also R4 in `head-plc/bench/BENCH-FA.md` §3) puts bench work on a separate laptop, and §1.1 of `docs/HEAD-PLC.md` says to use a separate laptop, not the machine PC, while T13 runs the host stop path on the machine PC. Whether and how those rules admit the T13 link to the machine PC is hamed's reading and is open (§12.9); no T13 window is committed before he records it, and in any case not before Part A is done and G1 to G3 have passed. The mode checks neither. Neither hamed's reading nor Part A has a field in the gate file. G1 to G3 could be checked through the gate file's per-gate fields, but those are recorded as `pass` before the overall verdict only if hamed takes §12.12 (S14's drop already waits on such a record for G3). Whether `plc-t13` should then also require G1 to G3 recorded as `pass` is open under §12.9. | ZMC connected and gantry board heard (machine evidence is allowed). Connection #3 writes STOP_REQ. Connection #1 polls **read-only**. With no HOST_HB (#2 is never connected in this mode, §2.1), the PLC sits watchdog-tripped throughout, which is expected (§7.1). | Queued head writes, HOST_HB, ARM to the PLC, or the gantry token: the backstop refuses every gantry MOVE. |
| `plc-machine` | `verdict = GO` and the recomputed entry hash matches. | Normal production. | Send any head UDP datagram (the guard, §3.1) or HOME (§3.3). The mode is unreachable today. |
| `refused` | Anything else: a parse error, an unknown key value, a gate mismatch, headplc.ps1 missing, latched evidence, or the latched end of a T13 window. | Gantry motion under `vendor-udp` rules, plus the gantry board's stop frames. Head outputs are refused with `head_backend_refused`, and **Arm is refused**. | Send any head datagram or PLC write except the stop leg, if it is already open. |

**The end of a T13 window.** Under `plc-t13` the server compares the current UTC time with `t13_window.to` on every
tick. When `to` has passed, it calls `Enter-SafeState` (:8701) with a new cause, `head_backend_t13_expired`, added to
`journal_store.py` CAUSES (:419) beside `head_backend_evidence`. It writes a `head.backend` journal row naming the
expired window and latches `refused`, whose rules then apply: Arm is refused, and no PLC write is sent except the stop
leg if it is already open. As for any latched `refused` (§1.3), only a restart leaves it.

**What machine_sim can prove under `plc-sim`, and what it cannot.** `scripts/sim/machine_sim.ps1` is the ZMC stand-in
named above, and three of its properties limit it:

- It **replaces Send-Head-Udp** (its :968) with a call into its own head-board model. Under `plc` nothing should reach
  that function, so the plc-sim tests that use machine_sim assert that its head model receives **zero** frames. The
  guard line itself is tested on the server's real function text (`test_head_plc_translate.ps1`), never on the stand-in.
- Its **clock is a model clock** (its Get-MonoMs and Start-Sleep), while `mock_plc_serve.py` runs in real time in another
  process. Coupling the two would make every test timing-dependent. So:
  - **Model-clock tests** (the cycle under machine_sim) use the **fake sidecar**: a scripted HL1 stub driven on the model
    clock, which answers REQ, TOK and REL and keeps its own Z counts.
  - **Real-time tests** (the sidecar against the mock) use no machine_sim. They assert order, not time.
- Its physical monitors (`drag`, `z_down_moving`, `after_stop`) watch **its own lift model**. Under `plc` the Z counts
  live in the fake sidecar instead. The fake sidecar therefore mirrors each DONE count into machine_sim's lift model, so
  `drag` (a nozzle below clear while the gantry moves) still fires. A test proves the mirror: a scripted Z left down
  during a gantry MOVE must raise `drag`.

That is still the author's model of the machine, as machine_sim's own header says. It proves the server does what it is
written to do; it measures nothing about the PLC.

Why `t13` exists: T13 (`docs/HEAD-PLC.md` §7, row T13; `head-plc/bench/BENCH-FA.md` card T13, "only after host
integration") times when the gantry-board and ZMC stop frames leave the PC, first with the PLC cable pulled and then
with the PLC in STOP. That needs the real stop path, the ZMC and the gantry board, and **no motion and no head writes**.
G6 needs T13, and B's gate made T13 impossible. Card T13 of `head-plc/bench/BENCH-FA.md` names its prerequisite as a host
integration under the name `Send-Head-Udp`; this design reads it as the host integration of this document (the
sidecar's link worker and the stop leg on #3), not as a translator behind that name (§3.1).

**Status, 2026-11-03 (step S3).** Written: the gate validation with the recomputed GO hash, the mode rules in `Resolve-HeadBackend`, the T13 window check, and the latch on the end of a T13 window (`head_backend_t13_expired`). The latch runs on every tick through `Invoke-HeadEvidenceCheck`, called from `Update-BoardReports`. `plc-machine` resolves to `refused` in every case in S3. The two cause names are not yet registered in `journal_store.py`; see `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S3).

**Status, 2026-11-03 (step S3b).** Registered: `head_backend_evidence` and `head_backend_t13_expired` in `journal_store.py` `CAUSES` (kind `safe_state`, severity `stop`), with their `SAFE_STATE_RULES` entries, under `CLASSIFIER_VERSION` 19. Not registered, and not emitted in S3b: the `head.backend` row that the T13 expiry is to write. The expiry's `safe_state` row carries its cause and the window's end in its reason (`docs/SAFETY-RESIDUALS.md`, step S3b, open item 1).

### 1.5 Machine evidence

Each item below is evidence that the machine is present:

1. `$controllerConnected` (ZMC), unless `$script:zmcSimulated` is set. `scripts/sim/machine_sim.ps1` gains
   `$script:zmcSimulated = $true` beside its `$script:controllerConnected = $true` (its :1372) in step S3, and no other
   file sets it. `test_head_backend_resolve.ps1` pins that `webui-server.ps1` never sets it.
2. A local NIC address inside the /24 of `$ZmcIp`, `$GantryIp` or `$HeadIp`.
   - Loopback addresses (127.0.0.0/8, ::1) are never counted. machine_sim sets `$ZmcIp = 127.0.0.1` (its :1370), so a
     derived 127.0.0.0/24 must not match the loopback adapter.
   - The NICs are enumerated at startup, and again only after `NetworkChange.NetworkAddressChanged` fires.
   - The handler is **C#** (`SmtHeadPlc.V1.NetWatch`, in the same C# 5 source as the stop leg). It only sets a
     `volatile bool`. The tick reads and clears that flag and re-enumerates on the main thread.
   - A PowerShell scriptblock delegate is **not** used. The event fires on a thread-pool thread with no runspace, and on
     PS 5.1 that throws and takes the process down.
3. A gantry board report heard by Update-BoardReports, unless `$script:zmcSimulated` is set (machine_sim feeds its own
   gantry position stream into `$boardRx`, its :1340).

In `plc-sim` or `plc-bench`, the first evidence calls `Enter-SafeState` (:8701) with cause `head_backend_evidence`, then
latches `refused`. A journal row records which evidence it was. The cause is added to `journal_store.py` CAUSES (:419).

[Corrected in place, 2026-11-05 (combined review, item g1-1): the code did not do this in this order. `Invoke-HeadBackendLatch` set `refused` first and called `Enter-SafeState` afterwards, and every gate of the PLC stop leg and of the gantry-token revoke reads the backend, so the stop the latch itself triggered fired no `STOP_REQ` and revoked no token. The latch now remembers the mode it replaces (`$script:headBackendPre`, set only when that mode was `plc-sim` or `plc-bench`), and the gates of the leg, of its verdict and of the revoke read it when the backend reads `refused`. The backend still reads `refused` from the flip on, so Arm is refused and no head frame is sent, as section 1.4 says; what is still sent is the stop leg that was open, for every stop taken after a latch that came from `plc-sim` or `plc-bench` until the process restarts. A `refused` that the resolver itself produced (a bad file, a gate mismatch, the end of a T13 window) has no remembered mode and fires nothing. Not a safety function; the standing residuals of `docs/SAFETY-RESIDUALS.md` hold.]

**Status, 2026-11-03 (step S3).** Written: the three evidence items as `Test-HeadMachineEvidence`, a pure function over the values it is given; the NIC flag, set only by the C# handler of `SmtHeadPlc.V1.NetWatch`; `$script:zmcSimulated`, set in `scripts/sim/machine_sim.ps1` and in no other file; and the latch in `plc-sim` and `plc-bench` through `Invoke-HeadEvidenceCheck`. Not written: the journal row that names the evidence, because the kind `head.backend` is not registered yet.

**Status, 2026-11-03 (step S3b).** The latch's `safe_state` row now classifies under its cause (`head_backend_evidence`), and its reason names the evidence, for example `machine evidence under plc-sim: ZMC connected`. The separate `head.backend` row is still not written, because that kind is not emitted in S3b.

### 1.6 What the operator does and sees

- **The operator does nothing day to day.** hamed edits `head-backend.json` and restarts. The operator never switches
  backends from the UI, and no route changes the backend.
- **The header chip** comes from `/api/status.head_backend`. Its English and Persian go through a REFUSAL_CODE_FA-style
  lookup.

| Backend | Chip (en) | Chip (fa) | Colour |
|---|---|---|---|
| vendor-udp | Head: vendor board (UDP) | هد: برد سازنده (UDP) | grey |
| plc-sim | Head: PLC SIMULATOR, no machine | هد: شبیه‌ساز PLC، بدون ماشین | blue |
| plc-bench | Head: PLC BENCH session X, no machine | هد: PLC روی میز آزمون، بدون ماشین | amber |
| plc-t13 | Head: PLC T13 window until HH:MM UTC, stop path only | هد: PLC، پنجرهٔ آزمون T13 تا ساعت HH:MM، فقط مسیر توقف | amber |
| refused | Head: REFUSED: why | هد: رد شد: دلیل | red |

- In `refused`, the Arm button shows `انتخاب پشتیبان هد رد شد؛ مسلح‌سازی ممکن نیست: <why>`.
- Startup prints one console line. A journal row of kind `head.backend` (new in EVENT_KINDS, `journal_store.py:304`)
  records the backend, mode, host and gate hash.

**Status, 2026-11-03 (step S3b): superseded in part for S3b.** The header chip is written with plain labels, as the step brief requires: `Head:` followed by the backend name from `/api/status.head_backend.backend`, and `unknown` before the first status arrives. It carries no reason, no window, no colour and no Persian text. The table above is the target for S13 and is not met in S3b. The startup console line is not written in S3b, and no `head.backend` row is written at startup.

---

## 2. Link architecture

### 2.1 Processes, threads, runspaces

| Process | Thread or runspace | Owns | Connection |
|---|---|---|---|
| `webui-server.ps1` (PS 5.1 x86) | main thread | HTTP loop, tick, all `zmotion.dll` calls, the HL1 client (non-blocking socket), the lease sender (the tick and Step-HeadPlcLink, §2.4) | uses #3 through `Fire()` (Invoke-Stop, Stop-HomingSearch and the PLC arm sequence, §4.2); the HL1 client on 127.0.0.1; no PLC connection of its own |
| same | door runspace (8081, `$stopSentinelWorker` :8717) | the door. It calls the stop leg's static `Fire()` through `$stopSync.headPlcStopType` (a type-name string resolved with `-as [type]`). **No Add-Type in the runspace.** It reads `$stopSync.headBackend` into `$script:headBackend` (§3.1). | uses #3 |
| same | C# `HeadPlcStopLeg` keeper (background `Thread`, `IsBackground = true`) | reconnects #3, reads D100 on #3 every 1 s for liveness, sends a pending (coalesced) STOP_REQ write, reads the replies (matched by MBAP transaction id), reads back, gives the H12 verdict, resends once if needed (the condition is pinned in step S5; §6.3) | **#3 `stop`** |
| `head_link_service.py` (`python -I`, started by the server) | link worker | `HeadLink(PlcLink)` with main and hb transports and `stop=None`, `QueuedWriter(link, max_queue=32, max_age_s=5.0)`, the status poll, the token arbiter, dispatch-time checks, the STOPACK and ACKRESTART handling (§2.3) | **#1 `main`** |
| same | heartbeat | `LeasedHeartbeat`: `HeadLink` is built with `hb=<#2 transport>`, `autostart_threads=False` and `external_heartbeat=True` (all existing `PlcLink` constructor arguments), so `open()` starts no heartbeat thread of its own and `health()` does not report HEARTBEAT_NOT_RUNNING. `PlcLink.open()` would still write one HOST_HB beat on #2 before it connects #1 and checks the contract, so `HeadLink` overrides `open()` too: it connects #1 through `_connect_main_locked()` and runs the §2.7 check first, connects #2 only after that check passes (never in `plc-t13`), and writes no beat until the §7.1 conditions hold. The sidecar's own thread calls `link.heartbeat.beat()` every 100 ms only while the beat conditions hold (§7.1). | **#2 `hb`** |
| same | HL1 server and writer | one loopback TCP client (the server). The writer thread never blocks the link worker, and ST lines are coalesced (§2.3). | 127.0.0.1 |
| same | nudge listener | a loopback UDP port for the C# leg's `STOPPED` nudge (§6.3) | 127.0.0.1 |
| same | parent watch | `--parent-pid`. On Windows, `OpenProcess(SYNCHRONIZE)` + `WaitForSingleObject` through ctypes. Elsewhere, an `os.kill(pid, 0)` poll. Stdin EOF is a second signal. | none |

**Connections counted.**

- #1 `main` and #2 `hb` from the sidecar, and #3 `stop` from the server, make 3 host connections.
- GX Works2 at the bench makes 4. That equals `mock_plc.serve`'s `max_connections=4`, and G5 requires it
  ("at least 3 host connections plus GX Works2").
- **The 8081 door opens no connection.** It shares #3 through the static type. `docs/HEAD-PLC.md` §4.6 says the door
  needs its own PLC session, and §4.7 counts "main, door, link worker". This design deviates: the door and the main
  thread share the server's #3 through `Fire()`, which never blocks the other (§6.3). S0 amends both sections
  docs-first and records why (§12.16).
- **The parent-death STOP_REQ goes on #2** (§7.3), not on a stop connection. That deviates from H12. #2 is chosen
  because it is idle once the parent is dead, while #1 may be mid-transaction. It is recorded in S0 too.
- **And a single first write.** H12 writes STOP_REQ = 1 twice before any read. `Fire()` writes once, and the keeper
  sends the second write of `stop_door_writes = 2` only if needed, after reading the reply. The condition is pinned in
  step S5. The reason (§6.3): `Fire()` must make one non-blocking send and never wait for a reply (its only wait is
  `Monitor.TryEnter(_sendLock, 5)`, at most 5 ms). That is a second deviation from H12 (§12.16). Aligning with H12's
  two writes instead is a change taken in S5 with its own record.
- If the clone serves fewer than 4 connections, G5 fails. The F1 interleaved heartbeat (hb on #1) is a decision for
  hamed (§12.13), because it weakens H3.

`plc_link.PlcLink` requires distinct transports, which holds: #1 and #2 are separate `ModbusTcpTransport`s, and #3 is
not in Python at all.

### 2.2 Starting the sidecar

[Narrowed in place by step S7b: the server starts the sidecar under `plc-sim` and `plc-bench` only, as the step brief has it. `plc-t13` and `plc-machine` start none in S7b. The arguments, the quoting and the handshake below are as S7b writes them. See the S7b status in section 10 and `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S7b), departures 2, 5 and 6.]

- The server starts it only when `$script:headBackend` begins with `plc-`. It uses `[Diagnostics.Process]::Start` with
  the `link.python` executable.
  - **The arguments:** `-I "<scriptDir>\head_link_service.py" --parent-pid $PID --host <ip> --port <p> --mode <mode>`.
  - The script path is **absolute and quoted**, using the same quoting rule as `ConvertTo-ArgText`
    (`scripts/run_ps_tests.ps1:94`), with a server-side copy of that function.
  - The command line therefore contains `$root` and `\head_link_service.py`. Stop-Ours (`Launch-SMT-Studio.ps1:357-378`)
    needs both: it skips any command line without `*$root*`.
- The working directory is the repo root.
- `plc_link.py` is loaded with `importlib.util.spec_from_file_location` from `head-plc/host/plc_link.py`.
  - **It is registered first:** `sys.modules["plc_link"] = module` before `spec.loader.exec_module(module)`.
  - Without that, `dataclasses` together with `from __future__ import annotations` fails at import (verified with
    `python3 -I` 3.13: `AttributeError: 'NoneType' object has no attribute '__dict__'`).
  - `test_head_link_service.py` imports the sidecar the same way.
  - With `-I`, nothing from the current directory or `PYTHONPATH` is imported.
- **Standard streams.** Only `READY` uses stdout.
  - The server sets `RedirectStandardOutput = $true` to read the first line and `RedirectStandardError = $false`.
  - After `READY`, the sidecar flushes and closes stdout (fd 1). It points `sys.stdout` and `sys.stderr` at
    `logs\head_link_service.log`, which is size-capped and rotated.
  - No later print can fill the roughly 4 KB Windows pipe that the server never reads again.
- The handshake:
  1. The sidecar binds TCP `127.0.0.1:0` and UDP `127.0.0.1:0`. Its first stdout line is
     `HL1 READY port=<tcp> nudge=<udp>`.
  2. The server reads that line with a 5 s bound, then connects.
  3. The server's first line is `HELLO token=<128-bit hex> pid=<server pid> main_tid=<ManagedThreadId>`.
  4. The token also goes on the sidecar's **stdin**, not in argv, because argv is visible to other processes. Stdin
     then stays open, and EOF on it means the parent is gone.
  5. A connection whose first line is wrong is closed.
  6. The server passes the nudge port to the C# leg (`HeadPlcStopLeg.SetNudgePort`).

### 2.3 HL1: the server ↔ sidecar protocol

One ASCII line per message: `VERB k=v k=v ...\n`.

- Keys are `[a-z_]+`. Values are `[A-Za-z0-9_.:+-]+`. Values contain no spaces, and there is no JSON. A list uses `:`
  as its separator (`z=-3300:0:0:0:0:0:0:0`).
- PS 5.1 parses a line with `-split ' '` and `IndexOf('=')` into a hashtable. A malformed line is counted and dropped.
- Numbers are written and parsed with `[Globalization.CultureInfo]::InvariantCulture`.
- **The sockets never block.**
  - The server's HL1 socket has `Blocking = $false`. Every send checks `Poll(0, SelectWrite)` first.
  - A `WOULDBLOCK` (10035) or a short send is treated as **HL1 loss**, not waited out. [S7b: the code reads the condition from `SocketErrorCode`, `WouldBlock`, which is 10035 on Windows and errno 11 on Linux .NET; see the S7b addendum in `docs/SAFETY-RESIDUALS.md`.] Supervision restarts the
    sidecar (§2.6), and the lease stops, so the beat stops (§7.1).
  - The sidecar's writer thread owns its socket. It keeps an ordered outbound queue for RES, GRANT, DENY and LINK lines,
    and **a single slot for ST**, where the newest line replaces an unsent one. A server that stops reading for 30 s
    therefore cannot block the link worker or fill the buffer with stale ST lines.

| Direction | Verb | Example | Meaning |
|---|---|---|---|
| S→P | `REQ` | `REQ id=812 op=MOVE_ABS ax=2 tgt=-3300 spd=1000 acc=20000 want=Z` | submit one queued write. Every Z move carries `want=Z`: the arbiter grants a Z token **atomically on receipt**, or answers `RES st=REFUSED why=token` while G is held or pending (§5.3). No separate round trip. [Superseded in place by step S11b, which extends `op` with three more values: `REQ id=815 op=ARM`, `REQ id=816 op=CLEAR_FAULT epoch=12` and `REQ id=817 op=SET_COUNT ax=0:1:2:3 val=0`. See the S11b status below this table.] |
| S→P | `CFG` | `CFG id=821 wdog=<ms> vpol=<0/1> zlo=<count> zspd=<p/s> zacc=<p/s²> rspd=<p/s> racc=<p/s²>` | run `write_config` on the link worker, serialised with the queue and outside QueuedWriter (§2.4). CFG_Z_LIMIT_HI is not carried: the sidecar leaves ArmConfig's default 0 (the top), which §4.4 relies on. The answer is `RES id=821 st=DONE` when the block write returned (the words are written, not yet in force: ARM latches them), `st=DROPPED why=stop` when a stop moved the generation after receipt, or `st=REFUSED why=write_failed` when the write raised a transport error, which the arm sequence reports as `head_plc_not_armed` naming the config write, never as a `head_plc_nak_*` code. It never passes QUEUED, WRITING or ACKED. A CFG line that lacks any of `wdog`, `vpol`, `zlo`, `zspd`, `zacc`, `rspd` or `racc` is answered `st=REFUSED why=bad_cfg`: the sidecar never fills a missing word from ArmConfig's defaults, and only CFG_Z_LIMIT_HI keeps its default 0. Only the PLC arm sequence sends it (§4.2, step 7). |
| S→P | `TOK` | `TOK id=813 want=G` | ask for the gantry token. Routes wait for the answer with a bound; the executor polls it on later steps (§5.1). |
| S→P | `REL` | `REL tok=G gepoch=41 idle=1 att_ms=12` | release a token, with the idle attestation's age |
| S→P | `LEASE` | `LEASE n=99120 tid=1 resetwin=0 stopgen=7 armgen=7` | main-thread lease (§7.1), sent by the tick and by Step-HeadPlcLink. [Superseded in place by the step S10b status in section 10: the line also carries `fit=` and `r8ok=`.] |
| S→P | `STOPPED` | `STOPPED gen=8 epoch_seen=12` | the server ran a stop (H14 bookkeeping). It is sent non-blocking after `Fire()`. It is also one of the three generation bumps (§6.3): if the UDP nudge, which `Fire()` sends before the STOP_REQ bytes, was lost, the generation moves here instead, after the STOP_REQ write. Neither the nudge nor this line is guaranteed to be read before the PLC receives STOP_REQ (§6.3). [Written in place by the combined review fixes, group sidecar, 2026-11-05 (item 75): the sidecar requires both `gen=` and `epoch_seen=` to be whole numbers (else the line is malformed), bumps its generation, and stores `epoch_seen` as `server_epoch_seen`. Nothing reads that value yet, so the line does not use the server's reading of STOP_EPOCH; the generation bump is all it does.] |
| S→P | `STOPACK` | `STOPACK fire=31 epoch=13` | the C# leg's verdict for fire 31 was ACKNOWLEDGED, with STOP_EPOCH 13 read back. It enables `HeadLink.send_stop()` to report that verdict once, so plc_link's own `resolve_stale()` can run (below). |
| S→P | `RESOLVE` | `RESOLVE id=820` | run `resolve_stale()` now. Sent only by the PLC arm sequence, and only from the Reset route (§4.2, step 5). [Written in place by step S11b: `RESOLVE id=820 [seq=S]` is answered by exactly one terminal `RES` line, `st=DONE outcome=nothing|consumed|lost_consumed` (with `ack=` and `err=` for `consumed`) or `st=REFUSED why=lease|link_down|seq_mismatch|not_consumed|stop_not_confirmed|still_unresolved|bad_req`. It always needs a fresh lease. See the S11b status below this table.] |
| S→P | `ACKRESTART` | `ACKRESTART boot=4 by=operator` | the operator confirmed a PLC restart in the Reset dialog. The sidecar calls `link.acknowledge_restart()` only if `boot` equals the BOOT_COUNT it reads now. [Written in place by step S11b: the line is `ACKRESTART id=N boot=B by=operator`, `by=operator` is literal, and the answer is one terminal `RES`, `st=DONE outcome=acknowledged|nothing boot=B` or `st=REFUSED why=bad_req|lease|link_down|boot_mismatch`. The BOOT_COUNT is that of the status the link worker has just read.] |
| S→P | `SUSPECT` | `SUSPECT axes=0:1:2:3:4:5:6:7` | counts the server marks suspect (§4.5) [Written in place by step S11b: an optional `id=N` asks for an answer, `RES id=N st=DONE suspect=<mask>`, and the `ST` line carries `suspect=<mask>`, which is the server's mask OR-ed with the sidecar's own `suspect_lost` (decision 22).] [Written in place by step S11e: the server sends the line without an `id` whenever its mask differs from the mask this sidecar is known to hold, again after a sidecar restart, and before every `TOK`; it reads the effect back from `suspect=` on the next `ST` line. No verb, field or word is added. The mask is the host-side suspect state of section 4.5, over the fitted nozzles that are not parked.] |
| S→P | `BYE` | `BYE` | orderly shutdown (§7.3) |
| P→S | `SUBMITTED` | `SUBMITTED id=812` | the line was parsed |
| P→S | `RES` | `RES id=812 st=QUEUED` … `st=WRITING` … `st=ACKED seq=5521` … `st=DONE` / `st=REFUSED why=busy` / `st=DROPPED why=stop` / `st=EXPIRED` / `st=LOST why=sidecar_restart outcome=consumed` | per-ticket progress. [Written in place by the combined review fixes, group sidecar, 2026-11-05: `st=WRITING` is now written by the real sidecar (item 6). It comes once per `REQ`, from the queued writer's thread immediately before the first byte of the command, after `QUEUED` and before `ACKED`. It is not written for a resend, for the re-drive of an unresolved command, for a `CFG` job, for a verb, for a refusal made by the sidecar before the write, or for BYE's DISARM. A command that a PLC restart finds written and not consumed ends `st=LOST why=restart outcome=unknown`, as an unconfirmed one ends `st=LOST why=unconfirmed outcome=unknown`; it used to be `st=REFUSED why=restart` (item 36). A request still queued when the link goes down is answered `st=REFUSED why=link_down` (item 9). The lines the sidecar writes are pinned in `head-plc/host/sidecar_wire_vectors.txt`, which `scripts/test_head_sidecar_wire.ps1` replays into the server's own ticket logic.] |
| P→S | `GRANT` / `DENY` | `GRANT id=813 tok=G gepoch=42` / `DENY id=813 why=z_not_up ax=2` | gantry token answers |
| P→S | `ST` | `ST age_ms=12 epoch=… boot=… fault=… fcode=… state=… cause=… link=… contract=… ack_seq=… hb_age=… wdog=… busy=<mask> valve_cmd=… valve_state=… valve_policy=… done_seq=… done=<mask> aborted=<mask> cv=<mask> z=<8 counts> r=<8 counts> suspect=<mask> awdog=… afm=…` | one per pass of the link worker. The worker waits 100 ms after each pass, and the pass takes as long as its PLC reads take. `age_ms` is the age of the PLC read the line is built from, taken when the line is written (item 11; it was always 0 before). **Per-axis DONE, ABORTED, BUSY and COUNT_VALID are masks** (bit a = axis a). [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 75): the example used to read `state=… cause=… epoch=… boot=… ack_seq=… mb_seq=… done_seq=…`, with no `suspect=`, `awdog=` or `afm=`, and a cadence of "50 ms while a ticket is in flight". The code writes the fields above, in that order, and no `mb_seq=`; there is no faster poll while a ticket is in flight. The field order is pinned by the real sidecar's test and compared with the fake sidecar's by `scripts/test_head_sidecar_wire.ps1`.] [Written in place (item 12): when a command holds the link lock for more than 50 ms the worker does not wait for it. It writes an ST from the newest STATUS any thread read (the command thread reads one while it waits for an acknowledgement), with that read's real `age_ms`, **without** `done`, `aborted`, `cv`, `z` and `r`, and it skips the pass's `CFG` and verb jobs. The server reads an absent mask as not done and an absent count as unknown, so the shorter line only withholds. `loop_stale` is refreshed in that pass only while that STATUS is younger than 0.5 s, so a command that never lets go still stops the beat. The server's 300 ms rule (the line's `age_ms` plus the time since it arrived) is unchanged, and a PLC that stops answering is judged as before.] |
| P→S | `LINK` | `LINK st=up` / `LINK st=down` / `LINK st=contract_mismatch` | link state changes, written when the state differs from the one last written. The line carries `st=` and nothing else. [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 75): the example used to read `LINK st=up ack_seq=… mb_seq=…`, `st=down why=…` and `st=contract_mismatch magic=… layout=…`. The code writes none of those extra fields (the reason goes to the sidecar's log). The fake sidecar's up line still carries `ack_seq=0 mb_seq=0`, which the server reads and ignores; `scripts/test_head_sidecar_wire.ps1` lists that as the one known difference.] [Written in place (item 13): a `LINK`, `RESTART` or `UNRESOLVED` line written while no client is connected is kept (the newest `LINK`, the newest `UNRESOLVED`, and up to 8 `RESTART` lines in order) and is written first when a connection's HELLO is accepted, so a link that comes up before the server connects is not lost. A connection that has not said a valid HELLO is sent nothing.] |
| P→S | `UNRESOLVED` | `UNRESOLVED seq=5521 op=VALVE_SET id=812` / `UNRESOLVED seq=none` | plc_link reported an UNCONFIRMED command (its `UNCONFIRMED` event, or the health flag UNRESOLVED_COMMAND). Sent when it appears and again when it clears. It is also sent for a SEQ that a previous sidecar left written but not consumed (the restart classification below). The sidecar takes `op` from MB_OPCODE (D160), which it reads beside MB_SEQ (D167) at open, sets `id=none`, and the server matches the line against the ticket the old sidecar left in WRITING or ACKED. When that case clears, the sidecar sends `UNRESOLVED seq=none`. The Reset dialog's unconfirmed-command line and the Reset route's `stale_ack` check read it (§4.2, step 5; §4.3). [Written in place by step S11b (decision 22, option A, pending): when the PLC has consumed such a SEQ the sidecar writes the line again with the words `state=consumed outcome=unknown ack=<ACK_STATUS name> axes=<mask>`. The first line, `UNRESOLVED seq=S op=OP id=none`, is unchanged.] |
| P→S | `RESTART` | `RESTART boot=4 lost=5521 lost_outcome=written_not_consumed` | REHOME_REQUIRED, or a SEQ the previous sidecar left unresolved (below) |

**H14 and restart handling in the sidecar** (the sidecar runs plc_link with `stop=None`):

- **The problem.** With `stop=None`, `PlcLink.send_stop()` returns NOT_SENT, so plc_link's `resolve_stale()` would
  always refuse. After a stop that followed an UNCONFIRMED command, every later send would be refused with
  UNRESOLVED_COMMAND until the sidecar restarted, and a restart forgets the unresolved command. Nothing ever called
  `acknowledge_restart()`, so after a PLC boot every MOVE and valve-ON would be refused with REHOME_REQUIRED.
- **`HeadLink`** is a subclass of `PlcLink` in `head_link_service.py`. Because `head-plc/` belongs to another team,
  `plc_link.py` is not edited.
  - It overrides `send_stop()` and `open()` (§2.1). The `send_stop()` override bumps `_stop_gen` and runs the stop
    listeners, as the base does, and writes nothing.
  - It returns ACKNOWLEDGED **once** for the newest STOPACK, and only if all of these hold:
    - that STOPACK's `epoch` equals the STOP_EPOCH it reads now;
    - STATE shows STOP_LATCHED;
    - the fire happened after the unresolved command was issued.
  - Otherwise it returns NOT_SENT with the reason.
  - plc_link's unchanged `resolve_stale()` then re-drives the stale command into the latched PLC, exactly as H14
    intends.
  - **Only `resolve_stale()` consumes a STOPACK.** The three generation bumps (the UDP nudge, HL1 `STOPPED`, an observed
    STOP_EPOCH advance, §3.4) call `HeadLink._bump_stop_generation()`, which does the override's first two steps
    (`_stop_gen += 1` under `_gen_lock`, then the stop listeners, so `QueuedWriter` drops its queued jobs) and never
    returns a verdict. A nudge that arrives after a STOPACK therefore cannot use it up before the PLC arm sequence's
    `RESOLVE`.
  - A test pins the override against plc_link's `resolve_stale()` with the mock's `drop_after` injection.
- **`ACKRESTART`** reaches `acknowledge_restart()` only from the Reset dialog's operator confirmation (§4.3). The ARM
  button never sends it.
- **A supervised sidecar restart** reads ACK_SEQ (D107), ACK_STATUS (D108), MB_OPCODE (D160) and MB_SEQ (D167) at
  open, **before** any CLEAR_FAULT. The server's ticket table survives the restart, and every ticket the old sidecar
  left in WRITING or ACKED is classified:
  - **consumed**, when the ticket's SEQ ≤ ACK_SEQ (serial compare). If it equals ACK_SEQ, ACK_STATUS gives the result;
    otherwise the result is unknown. Journal `head.plc_ticket` with outcome `lost: consumed`.
  - **written, not consumed**, when MB_SEQ equals the SEQ and ACK_SEQ is one behind. The new sidecar refuses every
    send (`UNRESOLVED_COMMAND`), and reports the SEQ on the `UNRESOLVED` line as well as on `RESTART`. A scanning PLC
    consumes it at its next scan (`head-plc/INTERFACE.md` §4.1 rule 4), outside any stop of ours, and it may have
    run. How the sidecar then clears it, and what outcome it reports, is open (§11.1). Until that is recorded, the
    sidecar keeps refusing and the PLC arm sequence refuses with `head_plc_unresolved_command`. [Superseded in place by the step S11b status below: decision 22, option A (pending), says how the sidecar clears it and what it reports. ~~The sidecar still refuses until a RESOLVE names the SEQ.~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 35): the sidecar still refuses until a RESOLVE clears the SEQ. A RESOLVE that carries `seq=` must name the SEQ held (else `seq_mismatch`), but a RESOLVE with no `seq=` clears it too. Whether `seq=` should be required is open under decision 22; the recommended option is to require it.]]
  - The sidecar reports either case with `RESTART lost=<seq> lost_outcome=…`.

**Status, 2026-11-03 (step S9b).** Written in the code commit of the step, as `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S9b) records. The classification runs once per sidecar process, at its first link-up, not at each open: the sidecar reads MB_OPCODE (D160) through MB_SEQ (D167) and takes ACK_SEQ and ACK_STATUS from the same status. When MB_SEQ equals ACK_SEQ it writes `RESTART boot=B lost=S lost_outcome=consumed ack=NAME`. When MB_SEQ is one ahead of ACK_SEQ it writes `UNRESOLVED seq=S op=OP id=none` and `RESTART boot=B lost=S lost_outcome=written_not_consumed`, and it refuses every later `REQ` with `why=unresolved` for the life of the process. Any other difference classifies nothing. On the server, `Set-HeadPlcRestartLoss` moves the matching tickets to LOST with why `sidecar_restart`: for `consumed`, the ACKED tickets whose SEQ is at or below `lost`, whose result is the ACK name only when the ticket's SEQ equals `lost` and unknown otherwise; for `written_not_consumed`, the one WRITING ticket, with an outcome that says nothing about whether it ran. Each ticket taken writes one `head.plc_ticket` row (section 8.4). Still open, with the step that owns each: a `consumed` restart while a ticket is WRITING, whose SEQ the server does not hold, is left alone; how an unresolved SEQ is cleared and what outcome it reports (section 11.1); and the ordinary DONE, REFUSED and EXPIRED rows, which no step names yet. [Superseded in place by the step S9c status in section 10: the DONE, REFUSED and EXPIRED rows are written in S9c, and the restart classification is unchanged.]

**Status, 2026-11-04 (step S11b).** The sidecar side of the arm sequence's vocabulary is written in the code commit of the step, as `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S11b) records. Nothing on the server sends any of it yet.
- **REQ operations** (strict keys: a key outside the operation's set, or a missing one, is `bad_req`): `REQ id=N op=ARM`; `REQ id=N op=CLEAR_FAULT epoch=E` with E from 0 to 65535; `REQ id=N op=SET_COUNT ax=<a:b:...> val=0` with distinct axes from 0 to 15, where `val` must be 0. They use the queued writer, so a stop drops them (`DROPPED why=stop`). The sidecar writes `ACKED seq=` for them and never `DONE`: the effect is read from ST.
- **Dispatch refusals** (checked under the link's lock before the first byte): ARM and CLEAR_FAULT `lease`, `rehome_required`, `host_silent` (a fresh status reads HOST_HB_AGE_MS above ACTIVE_WDOG_MS); ARM `already_armed`; CLEAR_FAULT `not_reset` (the epoch is not the STOP_EPOCH of a fresh status); SET_COUNT `r8`, `lease`, `busy`, `abort_hold`, and `token` (G held, a Z axis named).
- **Verbs run on the link worker**, so the reader thread never waits for the PLC. `RESOLVE`, `ACKRESTART` and `SUSPECT` are as the table above marks them. `SUBMITTED id=N` comes first and one terminal `RES` follows. A link that is not up answers `RES st=REFUSED why=link_down` at once, and a link that goes down refuses the queued verbs the same way.
- **RESOLVE has three cases.** A SEQ left by a previous sidecar: `not_consumed` until the PLC's ACK_SEQ reaches it, then the clearing of decision 22 (`outcome=lost_consumed`). An in-process unconfirmed command: plc_link's `resolve_stale()` runs, which stops first and so needs the STOPACK of section 2.3 (`stop_not_confirmed` without it), and a consumed answer is `outcome=consumed ack=<ACCEPTED|REJECTED> err=<name>`; a command still unconfirmed is `still_unresolved`. Nothing unresolved: `outcome=nothing`. A `seq=` that is not the one held is `seq_mismatch`.
- **A PLC restart voids a lost SEQ**, and the sidecar writes `UNRESOLVED seq=none`. The Z axes of a lost command's mask stay suspect (`suspect_lost`) until an accepted SET_COUNT names them.

The one loopback **UDP** path, the C# leg's `STOPPED` nudge to the sidecar, sets
`IOControl(-1744830452, [byte[]](0,0,0,0), $null)` inside a try (`SIO_UDP_CONNRESET` off; the call throws off Windows)
and catches `SocketException` 10054 on every send. ~~The sidecar's UDP receive does the same.~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 44): it does not, and it need not. The sidecar's UDP socket only receives and never sends, and Winsock reports WSAECONNRESET on a UDP socket only after that socket has sent to a port nothing listens on, so the condition cannot arise on it; `serve()` treats an `OSError` from the receive as an empty datagram in any case. CPython's `socket.ioctl` takes only `SIO_RCVALL`, `SIO_KEEPALIVE_VALS` and `SIO_LOOPBACK_FAST_PATH`, so `SIO_UDP_CONNRESET` could not have been issued there; the branch that claimed to was dead code and is removed. The guard on the C# leg, which does send, stays. A test pins that the sidecar's source has no `ioctl` and no send on that socket.]

### 2.4 Queue and result path: owner decision A

Owner decision A, 2026-11-02 12:10:25 UTC, is not re-asked. This design implements it as follows.

1. **Every mailbox command except STOP_REQ** (ARM, DISARM, CLEAR_FAULT, SET_COUNT, MOVE_ABS, MOVE_REL, VALVE_SET) **is
   queued** through `QueuedWriter.submit()` on the link worker.
   - The config write (`write_config`, CFG D144-D158) is not an opcode and QueuedWriter cannot carry it, so the link
     worker runs it itself, serialised with the queue. The server submits it with the HL1 `CFG` line (§2.3). The link
     worker records its own stop generation when it receives that line and refuses the write if a stop has moved that
     generation since (`plc_link.write_config` has no such check).
   - HOST_HB (D140) is not a command. It is the heartbeat worker's register, on its own connection, as `plc_link`'s
     three-transport design and `docs/HEAD-PLC.md` §4.7 lay out.
   - The RESOLVE re-drive (§2.3; §4.2 step 5) is not a new command. plc_link's `resolve_stale()` writes the stale
     command again, with the same content and SEQ, outside QueuedWriter. It does so only after the stop leg's verdict
     is ACKNOWLEDGED, into a PLC under STOP_LATCHED. A command the latch does not gate still executes when it is
     consumed. Under the contract (`head-plc/INTERFACE.md` §4.5 and §4.6) these are DISARM and a valve-off; a stale
     CLEAR_FAULT is also open under the latch, but it carries an epoch that the stop has since moved, so it is refused
     with NOT_RESET (§5.1 there). plc_link's docstring also names SET_COUNT, which the contract refuses under
     STOP_LATCHED, and the design treats SET_COUNT as one that may execute. This is why the dialog names the command
     first (§4.3).
2. **Results come back separately.** The server's ticket moves through
   `SUBMITTED → QUEUED → WRITING → ACKED → DONE`, or it ends `REFUSED`, `DROPPED`, `EXPIRED` or `LOST`.
   - **WRITING is not "sent".** It means the link worker has started writing the command and ACK_SEQ has not yet
     reached its SEQ. H8 (`head-plc/INTERFACE.md` §4.8) forbids reporting a command as sent before ACK_SEQ equals its
     SEQ, so no ticket label says "sent". A ticket whose SEQ is consumed with ACK_STATUS ≠ 1 ends `REFUSED` and is
     never shown as ACKED.
   - No API answer, journal row or UI label ever reports a later state than the one received.
   - Route answers carry `head_state: "queued"` or `"acknowledged"`, never "done", unless DONE arrived.
   - The page renders the Persian `در صف` (queued), `در حال نوشتن` (writing), `پذیرفته شد` (acknowledged) and
     `انجام شد` (done).
   - **When a Z ticket is DONE** (H8, `head-plc/INTERFACE.md` §4.8): DONE_SEQ has reached its SEQ, the axis's DONE bit is
     set and its ABORTED bit is clear.
     - A height is recorded only when COUNT_VALID is also set (§4.1).
     - A capped up move on an unknown count can be DONE and still record nothing.
     - DONE_SEQ alone also advances after an abort, so it never makes a ticket DONE.
3. **The stop never enters the queue.** It uses its own pre-opened connection #3, in the server process (§6).

**Submit is non-blocking.** `Submit-HeadPlcOp` writes one line on the non-blocking HL1 socket (§2.3) and returns
`@{ ticket = id; state = 'SUBMITTED' }` at once.

**Two functions read HL1. Both run on the main thread only.**

- **`Step-HeadPlcLink`** (new, narrow). It sends the `LEASE` line if one is due (every 250 ms). Then it drains every
  waiting line without blocking, using `Available` and `Receive`.
  - The drain updates tickets, the newest ST, grants and the link state.
  - It returns a **stop cause** (`head_plc_link_lost`, `head_plc_watchdog`, `head_plc_fault`) when one is due while the
    server is armed (§2.8, §4.6), or `$null`. It never calls Enter-SafeState itself; its caller does.
  - It calls nothing the tick calls. `scripts/test_supervision.ps1:422-430` forbids the homing functions, including
    Test-StopRequested, from calling `Invoke-MachineTick`, `Invoke-Supervision`, `Update-HeadPing`,
    `Update-BoardLiveness` or `Update-BoardReports`. Step-HeadPlcLink calls none of them. That check is textual and
    per function (Get-TopText), so the test gains two names:
    - **Step-HeadPlcLink joins `$homingFns`**, so its own text must name none of the tick's functions;
    - **Update-HeadPlcLink joins `$tickCallers`**, so no homing function, Test-StopRequested included, may call the
      tick's heavier step.
  - A re-entrancy flag makes a nested call a no-op.
  - **The wait's own words.** A stop that Step-HeadPlcLink causes inside a wait must not be worded as the operator's.
    Test-StopRequested records the cause in `$script:stopServedCause` before it returns `$true`. Wait-IdleServingStop
    (:8081, both variants), Exit-HomeSensor (:8138) and Invoke-GantryHome (:8296, :8312, :8319) pick their text from
    `$script:stopServedCause` after the stop. When it is a `head_plc_*` cause, they say
    `Stopped: the head PLC <link was lost | watchdog tripped | reported a fault> during <what>.` instead of
    `Stopped by the operator during homing (<what>).`, `The operator's STOP ended the wait for <what>.` or
    `Stopped by the operator during homing.`. The variable is cleared at the top of each wait. Under `vendor-udp` it is
    never set, and the vendor text is unchanged.
  - The first `safe_state` row carries the true cause (`head_plc_link_lost`, `head_plc_watchdog` or `head_plc_fault`).
    The route's own `Enter-SafeState … "homing_failed"` that follows (:10545) is a second stop, exactly as it is today
    after a door stop inside the same wait.
- **`Update-HeadPlcLink`** (the tick's step, inserted in Invoke-MachineTick :9550-9589 right after
  Update-BoardReports). It calls Step-HeadPlcLink, then does the heavier work: journal rows, stop-verdict updates,
  token release, NIC re-enumeration and supervision.

**Who calls Step-HeadPlcLink, under `plc` only** (inline backend test, §9.4):

- **Test-StopRequested** (:7963), right after the door check. If Step-HeadPlcLink returns a cause, Test-StopRequested
  calls `Enter-SafeState $text $cause` and returns `$true`, so the wait ends as stopped.
- Through Test-StopRequested, every wait that serves the stop:
  - Wait-IdleServingStop (:8077);
  - Wait-GantryServingStop (:8106), used by park (:10050, :10062) and the bottom camera (:11799);
  - Wait-SlicesServingStop (:8117);
  - Wait-HomeEdge and Wait-HomeEdges (:8152, :8185);
  - the stop-position wait (:10544);
  - Invoke-RaiseNozzlesForMove's loop (:6401);
  - Wait-HeadPlcTicket.
- **Wait-AxesIdle** (:2749) calls Invoke-SentinelStopIfRequested rather than Test-StopRequested, so it calls
  Step-HeadPlcLink directly.
- A static test asserts that each of these loops reaches Step-HeadPlcLink.

**The cycle executor** (`step_budget_ms 5.0`, `cycle.ps1:1129`) never waits. A `z` op submits, and the following
`wait_z` op (:2552-2558) checks the ticket state on later steps instead of `busy_until_ms`. Its gantry-token operations
are non-blocking too (§5.1). It never calls Test-StopRequested, Step-HeadPlcLink or any `Wait-*`. [Added 2026-11-06 (regression review fixes: docs, rank 44): `wait_z` is not unbounded. `Get-HeadPlcZWaitState` ends it as `refused` with the code `head_plc_ticket_lost` when a Z ticket is still SUBMITTED, QUEUED, WRITING or ACKED `HeadPlcZWaitMaxMs` (120000 ms, chosen, not measured) after it was born (commit f65e237, report item r1-10). That function is pure: the ticket is not changed, it stays open and its gates stay shut. A silent sidecar still ends the wait earlier, through the stale-ST cause.]

**Routes** (manual moves) use `Wait-HeadPlcTicket $id $untilState $boundMs`:

- The bound defaults to 1500 ms.
- It loops `Socket.Poll(20000 µs)`, then **`Test-StopRequested`**, which serves the door and calls Step-HeadPlcLink, on
  every iteration.
- When the bound runs out, the route answers with the state last received, honestly labelled.
- A route is therefore held up to its bound, where owner decision A's entry says the caller is never held for the
  PLC's round trip; that is decision 21 (§12.21), hamed's to accept or refuse.

### 2.5 Timeouts (regmap values are GUESS)

| Item | Value | Source |
|---|---|---|
| Modbus request and connect | 0.25 s / 0.5 s | `ModbusTcpTransport` defaults |
| ack_wait, resend | 250 ms, 2 | regmap timing |
| Status poll | 100 ms between passes of the link worker (~~50 ms while any ticket is in flight~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 75): not implemented. There is one cadence. While a command holds the link lock the worker writes the ST of section 2.3's item 12 note from the command thread's STATUS read]) | regmap |
| link_lost_after_missed_polls | 3 | regmap |
| HL1 READY / connect | 5 s / 2 s | this design |
| Route bounded wait | 1500 ms | this design |
| Auto-raise DONE wait | longest commanded travel at the clamped CFG speed and acceleration + margin (~~margin not yet chosen, set in S11~~ [Superseded in place by step S11d: **2000 ms**, see below]) [Added in place 2026-11-05 (item g1-31): never more than 120000 ms; see the cap paragraph below] | this design |
| Lease cadence / timeout | 250 ms / 1500 ms (decision §12.4, from `main_gap` data) | this design |
| `ST` stale at the server | after a drain: newest ST's `age_ms` + (now − its receipt) > 300 ms | 3 × poll |
| Reset window cap | 60 s, after which the sidecar ignores `resetwin=1` | this design |
| QueuedWriter max age | 5 s → EXPIRED | `QueuedWriter` |

**The auto-raise margin, chosen by step S11d (2026-11-04).** The bound on the auto-raise wait is `ceil(1000 x (D / v + v / a)) + 2000` ms, where D is the longest commanded travel of the raised set in counts and v and a are the configured `plc.motion.z_speed` and `z_accel` (the CFG ceilings are those numbers). `D / v + v / a` is never below the PLC's own trapezoid or triangle time, so it bounds the motion. **The margin is 2000 ms, in milliseconds.** Why: the host's path from a write to a DONE it can read is the queued write (ack wait 250 ms with two resends: up to 750 ms), the status poll (100 ms, ~~or 50 ms with a ticket in flight~~ [Corrected in place 2026-11-06 (regression review fixes: docs, rank 42): there is one cadence (item 75, the status-poll row above). The sum below, 750 + 100 + 300 = 1150 ms, was already worked with the 100 ms and is unchanged. **Known difference, listed here and not in the fake's own header:** the fake sidecar (`scripts/sim/head_plc_sim.ps1`, `Invoke-HpPoll`) still polls every 50 ms while a ticket is in flight and every 100 ms otherwise, so it can show a ticket DONE up to 50 ms earlier than the real link does; the 2000 ms margin is derived from the real link's figures, not from the fake's.]) and the staleness bound (300 ms), about 1150 ms in the worst case, leaving about 850 ms for a ramp end and run-on, neither of which is measured. It is above the 1500 ms route default, which the design says not to use. **Chosen by S11d, pending the T-tests that measure run-on (T8, T15).** A DONE that arrives after the bound leaves the nozzle undeclared, and the operator ticks it. The constant is `$script:HeadPlcInitMarginMs` in `headplc.ps1`.

[Added in place 2026-11-05 (combined review, docs group, item g1-31): **the bound has a cap of 120 s, so it is not always an upper bound.** `Get-HeadPlcInitBoundMs` returns `$script:HeadPlcInitMaxMs` (120000 ms) when the formula above gives more than that, and also when the configured speed or acceleration is below 1 or the travel is negative; `Wait-HeadPlcInitMove` clamps to the same constant again, and the assisted raise (`Get-HeadPlcAssistedRaisePlan`) takes its bound from the same function. The cap is reached when `D / v + v / a` is about 118 s or more (by arithmetic: with `plc.motion.z_speed` of 10 counts per second, a raise of 2000 counts needs about 200 s, so it is waited for 120 s and no longer; at the default 1000 counts per second the cap needs a travel of about 118000 counts). A raise that is still moving when the cap is reached is not aborted: the Reset reports the timeout (`timed_out`, and the step text "did not finish within 120000 ms"), the nozzle stays undeclared, the Reset window closes, and the move may still be in flight when it does. The direction is the safe one, because the host does not believe the nozzle is at its top; a raise that overruns its bound is shown to end that way by `scripts/test_head_plc_init.ps1` (G3, with a short bound), and the cap itself is shown by its check (H). Refusing such a plan up front, before anything is sent, is a new refusal on the Reset path; it is not made, and it is the owner's to decide (the recommended option is not to add it).]

**Staleness is judged by the newest ST line's own age, once the drain has finished.** A long wait that drained
throughout has a fresh ST. Code that did not drain drains first, takes the coalesced newest line, and only then judges.
A gap since the last *tick* never counts as staleness.

### 2.6 Reconnect and supervision

[Read in place by step S7b: Reconnect clears the supervisor's restart history, so the operator's press starts a new budget of five restarts. A supervisor stopped by its budget is started again at once by the press, and not five minutes later. See `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S7b), departure 3. The lease is sent from the main loop once per pass, not from the tick, until step S8 (the S7 departure 1, now real in code).]
[Superseded in place by step S8 (docs/SAFETY-RESIDUALS.md, 2026-11-03 (software, nothing fitted) - step S8): the lease is no longer sent from Invoke-HeadLinkPass. It is sent by Update-HeadPlcLink in the tick and by Step-HeadPlcLink in each stop-serving wait, so a wait that serves the stop keeps the sidecar's orphan clock running. Invoke-HeadLinkPass keeps the process, HL1-loss and supervision checks.]

- **The sidecar** reconnects #1 and #2 with backoff 0.5, 1, 2 and 4 s (capped at 4). It sends `LINK st=down` at the
  first missed-poll threshold.
- **The server** supervises the sidecar process.
  - On exit or HL1 loss, it restarts the sidecar with backoff 1, 2, 5 and 10 s, up to 5 attempts in 5 min. After that it
    stops until the operator acts.
  - The operator action is **`POST /api/head-plc/reconnect`**, labelled "Reconnect head PLC" (`اتصال دوباره به PLC هد`).
  - **It is not added to Get-RunBusyRefusal's `$readOnly` list** (:9632). That list is an allowlist, and adding the
    route would permit Reconnect during a run. A new `/api` route is refused during a running run by default, and
    `scripts/test_run_busy_allowlist.ps1` finds it.
  - The route itself also refuses with `head_plc_reconnect_busy` while `Test-RunActive` (:9602) is true, which includes
    a **paused** run (Test-RunBusy :9607 lets everything through while paused), or while the machine is armed.
- **The keeper** reconnects #3 on its own thread, with backoff capped at 2 s. Its 1 s D100 read detects a half-open
  connection. While #3 is down, the head leg of any stop is `NOT SENT`.

### 2.7 Contract check at open

On every (re)connect of #1, before any write:

1. Read STATUS D100 (24 words). Require IF_MAGIC D101 = `0x4850`, LAYOUT_ID D103 = `0x0195`, and version 1.
2. Read CAPS D128 (8 words): four 32-bit ceilings, CAP_Z_MAX_SPEED, CAP_Z_MAX_ACCEL, CAP_R_MAX_SPEED and
   CAP_R_MAX_ACCEL. `head-plc/regmap.json` gives each only a default of 0 ("not measured"), so there is nothing to
   compare them with. The values read are recorded and used as the ceilings of §3.2.
   - A cap of 0 refuses ARM, as the contract says.
   - CAPS carries no axis count. The nozzle count is `min($headCfg.nozzle_count, 8)` (§8.2).
3. Read ACK_SEQ and MB_SEQ for the restart classification (§2.3).

"Before any write" holds only because `HeadLink` overrides `open()` (§2.1): the base `PlcLink.open()` writes one
HOST_HB beat on #2 before it connects #1 and checks the contract. A test against the mock with `--inject wrong_layout`
asserts that no D140 write precedes the contract check.

A mismatch gives `LINK st=contract_mismatch`:

- ~~#1 keeps polling read-only for display.~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 75): the link is down while the contract is refused. The worker retries the open on its backoff and writes no ST, and nothing is polled for display.]
- #2 is not connected, so it never beats.
- No `REQ` is accepted (~~`REFUSED why=contract`~~ [Corrected in place (item 75): `REFUSED why=link_down`, because the link is not up]).
- The UI shows `head_plc_contract` ~~with the magic and layout read~~ [Corrected in place (item 75): the server's text says the program does not match this software; `LINK st=contract_mismatch` carries no magic or layout].
- Whether the stop leg #3 still writes STOP_REQ on a mismatched layout is decision §12.7. The recommendation is to
  write and cap the verdict at SENT NOT CONFIRMED.

### 2.8 Link-down and PLC self-stop behaviour

| Event | Effect |
|---|---|
| #1 down (3 missed polls), or `ST` stale by §2.5's rule | All Z beliefs become `unknown`, which is believed down (§5.4). The gantry token cannot be granted. Head ops refuse with `head_plc_link_down`. A running cycle faults (`Resolve-RunRefusal` code path, §8.1). **If armed: `Enter-SafeState` cause `head_plc_link_lost`**, which fires the stop leg on #3. |
| #2 down | No heartbeat, so the PLC's watchdog trips (STOP_CAUSE 4). The server sees it in `ST` and enters a safe state as in the next row. |
| **PLC self-stop while armed**: STOP_EPOCH advances with no Fire of ours in its verdict window, or STATE goes to STOP_LATCHED or WDOG_TRIPPED, or BOOT_COUNT changes | `Enter-SafeState` with cause `head_plc_watchdog` (STOP_CAUSE = WATCHDOG) or `head_plc_fault` (FAULT_CODE, for example PULSE_ENGINE with the axis from AXIS_FAULT_MASK, or a boot). The reason of a PULSE_ENGINE fault is in the best-estimate build's private word D1100+a, which the contract does not carry. The host never reads it, and the UI tells the operator to read it in GX Works2. The gantry, the run and the other legs follow, as on any safe state. Found by Step-HeadPlcLink, so a self-stop in the middle of a homing wait is acted on there. |
| #3 down | The stop leg is `NOT SENT` until the keeper reconnects. Arm is refused while #3 is down (`head_plc_stop_leg_down`): **the machine never arms while the head PLC's stop connection is down**. A loss of #3 while the machine is armed does not disarm it in this design: until the keeper reconnects, the head leg of any stop is `NOT SENT`, and a stop then reaches the head only through the heartbeat it ends; the PLC's watchdog is designed to abort when the beat stops, which is unproven until G6 (residual 11). Whether such a loss should enter a safe state, as a loss of #1 does, is open (§12.16). The gantry board's stop path is not checked at Arm and cannot be: it acknowledges nothing (residual 6). |
| sidecar dies | HL1 loss is treated as #1 down. The PLC starves of HOST_HB and trips its watchdog. If the PLC is armed when the sidecar dies because its parent died, the sidecar writes STOP_REQ first (§7.3). |

While the server is **disarmed**, a watchdog trip is the PLC's designed rest state (§7.1). It is not a self-stop, and
it does not enter a safe state.

---

## 3. Translator: all 12 Send-Head-Udp call sites

### 3.1 The rule

Send-Head-Udp (:813-836) gets **one guard line**, first in its body:

```powershell
if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { $script:headUdpError = 'head backend is ' + [string]$script:headBackend + ': no UDP head frame'; return $false }
```

- It **fails closed** and never translates. A vendor frame that reaches it under `plc` is a missed branch, and it is
  reported as a frame that did not leave.
- Under `vendor-udp` or an absent value (an empty string is treated as absent), the line does nothing. That keeps the 16
  test stand-ins and the golden output byte-identical.
- **The door's runspace.** `$stopSync.senderText` (:7692) copies the function text, but the copy reads a
  `$script:headBackend` that the door's worker preamble (:8717-8729) never defined, so the guard would pass there.
  - `$stopSync` gains `headBackend = $script:headBackend` (no cast). That works because resolution now runs at :27 and
    `$stopSync` is built later.
  - The preamble gains `$script:headBackend = $s.headBackend` (no cast). A test that builds `$stopSync` without the
    :27 resolution, as `scripts/test_stop_sentinel.ps1` does, leaves it `$null`, which the guard treats as absent.
  - That alone would still make the door record `106r head` with `ok = $false`. So **Invoke-SentinelDoor** (:8769)
    gets an explicit backend branch around its head frames (:8795-8809), below.
  - The not-applicable entry goes through a new worker-local helper, `Add-SentinelNotApplicable`, defined beside
    `Add-SentinelFrame` (:8755). It takes `ms` the same way and **does not touch** `doorFrameCount` or
    `doorNotSentCount`.

```powershell
function Add-SentinelNotApplicable($rec, [string]$f) {
    $ms = [Math]::Round([double]$s.clock.Elapsed.TotalMilliseconds - [double]$rec.t0, 2)
    [void]$rec.frames.Add([ordered]@{ f = $f; ms = $ms; ok = $null; na = $true })
}
# in Invoke-SentinelDoor, in place of the two head-frame blocks at :8795-8809:
if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') {
    Add-SentinelNotApplicable $rec 'head: not_applicable (head PLC)'
} else {
    # the existing 106r and blow-close frames, unchanged
}
```

- A `na` entry is not counted, so the 202 answer counts no head frame.
- The main thread's carry-out (`$script:preStop`, Invoke-SentinelStopIfRequested :8994) passes the record into
  Invoke-Stop unchanged.
- **How the software stop files it.** Invoke-SoftwareStop (:7722-7725) puts every frame whose `ok` is not `$false` under
  `frames_sent`, so an `ok = $null` entry would be reported as a head frame **sent**. Its loop gains one line first:
  an entry with `na` goes to a new `frames_not_applicable` list, never to `frames_sent` or `frames_not_sent`. The stop
  core's own not-applicable head entries (Send-StopFrame under `plc`, §3.3 row 11) are filed the same way. Under
  `vendor-udp` no entry carries `na`, and the record is byte-identical.
- The head leg from the door is `Fire()`, which runs before `$s.lock` is taken (§6.2).

Each queued call site (the vacuum, Z and rotation sites 2, 4, 5, 5a and 6 of §3.3) gets an **early PLC branch**: a typed
call to `Submit-HeadPlcOp`, written behind the inline backend test. Sites 1, 3 and 7 to 12 submit nothing (§3.3). In
particular the stop sites 11 and 12 never call `Submit-HeadPlcOp`, because the head leg of a stop is `Fire()` on #3 and
the stop never enters the queue (§6).

- The pure functions `ConvertTo-HeadPlcRequest` (typed op → HL1 `REQ`) and `ConvertFrom-HeadFrame` (vendor frame →
  typed op) exist for verification only.
- They map the 22-datagram golden (`docs/CYCLE.md:750`) and every frame in the vendor golden capture (S1) to the PLC
  op each one becomes, or to a documented refusal.
- The runtime **never** parses a vendor frame to decide what to send. That deviates from `docs/HEAD-PLC.md` §4.6
  ("keep the vendor frame strings as the internal command language … behind the name `Send-Head-Udp`"). The reason:
  a translator behind that name would turn every missed branch into a silent PLC write, where the guard turns it into
  a recorded frame that did not leave. S0 records the deviation.

**Status, 2026-11-03 (step S3).** Written: the Send-Head-Udp guard as the first statement of the body, `$stopSync.headBackend` and the door preamble line, Invoke-SentinelDoor's backend branch with `Add-SentinelNotApplicable`, and the `na` filing in Invoke-SoftwareStop (`frames_not_applicable`). Not written: the early PLC branch at each queued site, which is S9. Pending decision 16: under `plc` the door records `not_applicable`, and no head stop leg exists until S5 and S6, so a software stop under `plc-sim` or `plc-bench` sends no head stop anywhere. [Superseded in place by the step S6 status in section 6.2: under `plc-sim` and `plc-bench` the stop core, the homing stop and the door now fire the head leg.] [Superseded in place by the step S9 status in section 10: the early PLC branch at each queued site is written in S9.]

### 3.2 Units, scale, the 7.2 window

- **Scale.** Z: `pulses = round(mm × plc.z_pulses_per_mm)`. R: `pulses = round(deg × plc.r_pulses_per_deg)`.
  - Both use `[Math]::Round(x, [MidpointRounding]::AwayFromZero)` with InvariantCulture parsing.
  - A null scale refuses with `head_scale_unset`.
- **Sign.** The PLC contract's Z runs from CFG_Z_LIMIT_LO (regmap default -4200; under this design
  -round(z × `plc.z_pulses_per_mm`) with z at most 42 mm, §1.1) to CFG_Z_LIMIT_HI (0), with 0 at the top and down
  negative. The host's `z_heights` is positive for down, in `$headCfg.z_pulses_per_mm` units. The readback conversion
  is in §4.1. A test pins "down on the page is negative on the PLC" in both directions.
- **SPEED and ACCEL** come from `plc.motion`, clamped to `min(config, CAPS ceiling)`.
  - The existing per-nozzle `z_factor` (z-timing route :10701) multiplies **both** speed and accel. The window
    `t = ceil(1000 × SPEED / ACCEL)` ms is therefore unchanged by the factor.
- **The INTERFACE 7.2 window**, checked host-side before submit and refused with `head_plc_window`:
  - `t` in 50..5000 ms;
  - SPEED in 10..200000;
  - |DELTA| ≤ 999999;
  - ACCEL ≤ 4000000.

  The bench defaults (Z 1000/20000, R 5900/118000) give t = 50 ms, at the window's lower edge by construction.
- **Which opcode:**
  - MOVE_ABS only on a `z_known` Z (COUNT_VALID set and not suspect, §4.1).
  - MOVE_REL **only** for an up move on a `z_unhomed` Z (COUNT_VALID clear, or a suspect nozzle whose COUNT_VALID is
    still set, §4.4), capped as in §4.4; for a suspect nozzle the PLC also checks the limit and refuses with LIMIT (30)
    any raise that would end above 0.
  - R uses MOVE_REL. R has no datum on this machine: `r_steps` is relative today (:7265-7290).
- **Masks.** Every multi-axis command (auto-raise, raise-before-move, all-Z) has bits 4 and 6 masked out before submit
  (§3.4).

### 3.3 Site table

| # | Site | Vendor frame | PLC branch | Notes |
|---|---|---|---|---|
| 1 | Invoke-HeadInit :1969 | Z parameter set `50100.00p 61100p 6210p $zHigh 72100p $zAcc 8210p 91300p` | **Not sent.** Replaced by `write_config` (CFG D144-D158: watchdog, valve policy, Z limit low, speed ceilings), run by the link worker inside the PLC arm sequence, serialised with the queue (§2.4). | §4.2 |
| 2 | Invoke-HeadInit :1983 | `00<n>q` vacuum off, except kept nozzles | one masked `VALVE_SET`: mask = the non-kept bits, value = 0 | the belief follows the **VALVE_STATE readback** (D122), not the frame |
| 3 | Invoke-HeadInit :1998 | `101w` (head reset, homes the lifts) | **HOME (19) is reserved and never sent.** Replaced by the PLC arm sequence (in Invoke-Arm) and the raise and declare sequence (Invoke-HeadInitPlc). | §4.2. Sensor confirmation is lost: residual 13, §12.15. |
| 4 | Move-NozzleZ :6629 | `00<steps*sign><A..N>` | Move-NozzleZPlc: MOVE_ABS (`z_known`) or a bounded MOVE_REL up (`z_unhomed`), under the Z gate (§5.2) | **While the ticket is pending** (SUBMITTED to ACKED), the nozzle is believed at the **deeper** of its old and target heights, so a Z-down is believed down from the moment it is submitted. The height is recorded at **DONE with COUNT_VALID**, from the ST count converted by §4.1. Vendor behaviour (record even if the send fails, locked by test_event_log) is unchanged under vendor. |
| 5 | Send-VacuumFrame :7224 | `00<n>k` / `00<n>q` | **masked** VALVE_SET (INTERFACE §4.5, VALVE_SET): `mask = 1 << (n-1)`, `value = on ? mask : 0` | No read-modify-write of a 100 ms-old VALVE_CMD, so queued VALVE_SETs never overwrite each other. **Belief:** a pending VALVE-ON counts as ON from submit, and a VALVE-OFF keeps the nozzle counted as ON until VALVE_STATE reads 0. VALVE-ON is refused at dispatch when the lease is stale. |
| 5a | all-valves route :11104-11108 | 12 frames in a loop | **one** VALVE_SET over the effective nozzle mask | `machineState.last` names the effective count, not "All 12" |
| 6 | Move-NozzleR :7274 | `00<steps><a..n>` | MOVE_REL on axis 8+(n-1). Refused on parked nozzles 5 and 7. | the R count is shown, labelled "commanded" |
| 7 | Start-BlowPair :7300 | `00<n+12>k` | **refused**: `head_plc_no_blow` | no blow valve on the PLC |
| 8 | Start-BlowPair :7305 | `00<n+12>q` (close after a failed open) | not reached (7 is refused) | none |
| 9 | End-BlowPair :7320 | `00<n+12>q` | **Not reached, and no PLC branch.** Its only callers never run under plc: the purge (refused at its top, `head_plc_no_purge`) and the run's `blow_off` op (a plan that uses the blow is refused before its run, `head_plc_no_blow`). If it is reached anyway, the guard fails closed: no frame leaves, End-BlowPair returns `$false` and, as after any unsent close, leaves `b_<n>` believed open; a `blow_off` op then faults with `frame_not_sent`, and the purge reports that its closing frame did not leave. | none |
| 10 | Set-Lamp :7352 | upper `1025q/k` to the head | **refused**: `lamp_no_driver` (§3.6). The lower lamp `10190q/k` to the gantry is unchanged. | none |
| 11 | Send-StopFrame :8489 (stop core) | `106r` to the head, blow closes `00<k+12>q` | The head frames are **not sent**. The head leg is the C# `Fire()` (§6). The record lists them as `not_applicable: head PLC`, with the Persian text. | none |
| 12 | door Send-SentinelFrame :8747 (called from Invoke-SentinelDoor :8795-8809) | the same frames, from the door | Invoke-SentinelDoor's explicit backend branch (§3.1): no head frame is attempted, and a `na` entry is recorded. The door calls `Fire()` before `$s.lock`. | none |

Invoke-PurgePulse (:7375) reaches the head through Send-VacuumFrame and Start-BlowPair. Under `plc` it is refused at its
top with `head_plc_no_purge`, **before** the vacuum-off, so a purge never half-runs.

### 3.4 Dispatch-time refusals in the sidecar (closing the queue-to-dispatch gap, part 1)

The link worker re-checks each item under the arbiter lock **immediately before writing it**:

- **BUSY.** The axis bit is set in AXIS_BUSY_MASK (D119): `REFUSED why=busy` (module A would answer BUSY 32 anyway).
  D119 mirrors the contract BUSY bit, which a stop event clears in the same scan (`head-plc/INTERFACE.md` §5.1). So
  D119 cannot show a train that runs on after an abort, and this check does not prevent reason 4. Reason 1 is prevented
  by the host-side window check (§3.2).
- **Abort hold.** After it observes a STOP_EPOCH advance, the sidecar refuses MOVE_ABS and MOVE_REL on every axis whose
  ABORTED bit is set (`REFUSED why=abort_hold`) for `plc.abort_hold_ms`.
  - The default is 5000, the longest ramp time the 7.2 window admits. INFERRED: an abort is a decelerated stop at the
    move's own ramp (DOC, `docs/HARDWARE-FINDINGS.md` §25.7; `head-plc/INTERFACE.md` §7.2). T8 and T15 may shorten it.
  - Whether a train runs on at all is UNKNOWN until T8 and T15.
  - Auto-raise never addresses an aborted axis, because its COUNT_VALID is clear.
  - The hold also applies to the assisted raise (§4.4) and to a manual capped raise on an aborted axis. Inside the hold
    both are refused (`why=abort_hold`), and a Reset pressed inside it leaves those nozzles under the tick.
  - A move that still meets run-on takes reason 4: a latched PULSE_ENGINE fault and a stop, which moves nothing.
- **R8.** Any item whose AXIS_MASK contains bit 4 or 6, for MOVE_ABS, MOVE_REL or SET_COUNT, gives `REFUSED why=r8`.
  - SET_COUNT is included by this design's parking choice (§12.17), not by R8 as recorded: SET_COUNT writes only the
    module A mailbox and no channel word (`docs/HEAD-PLC.md` §11.5), and `plc_bench.py` allows it. The identifier stays
    `why=r8`.
  - The build itself holds the motion rungs of both axes and **does not refuse such a move**
    (`head-plc/INTERFACE.md`, the R8 paragraph of §7.2).
  - So the host first masks bits 4 and 6 out of every multi-axis command, and refuses single-axis requests with
    `nozzle_r8_parked`. The sidecar is the second line.
  - Valve bits 4 and 6 are not pulse channels and are not affected.
- **A Z REQ while G is held or a `TOK want=G` is pending** gives `REFUSED why=token` at receipt (§5.3). At dispatch,
  the item's Z token and `gepoch` must still be current.
- **MOVE or VALVE-ON while the lease is stale** gives `REFUSED why=lease`.
- **Anything while the item's generation is older than the current stop generation** gives `DROPPED`. The generation
  moves on the UDP nudge, on HL1 `STOPPED`, and when ST shows STOP_EPOCH advance (§6.3).
- **Anything while a SEQ is written but not consumed after a restart** gives `REFUSED why=unresolved` (§2.3).

**R8 under `plc`: nozzles 5 and 7 are parked** (decision §12.17, recommended option):

- They get no Z or R move and no SET_COUNT, and they are refused by the plan check (`nozzle_r8_parked`). R8 refuses only
  the moves of their Z axes (4 and 6); their R moves (axes 12 and 14) and SET_COUNT are refused by this design's own
  parking choice.
- Each Reset dialog asks for one look: "nozzles 5 and 7 are at their top stop". The answer is a **host-side
  declaration**, journaled as `head.reset_declared` with `r8_parked = true`. Nothing is written to the PLC.
- The gantry token's set (§5.1) excludes them **only while that declaration is current**. A PLC boot, an E-stop proxy
  event (§4.5) or a link loss clears it. [Written in place by step S11d: the declaration is written by `Invoke-HeadInitPlc` (one look, `r8_look=1`, or both nozzles ticked; one flag, `r8ok`, for both), and a BOOT_COUNT change or a link loss after it clears it. The E-stop proxy event is not yet a trigger: it is step S11e.] [Superseded in place by step S11e, for the last sentence of the note above: the E-stop proxy event is now a trigger. `Note-HeadPlcEStopEvent` clears this declaration on each of the five events of section 4.5, whatever `gantry.zmc_lost_stops` says. Nozzles 5 and 7 are not put in the suspect mask; their declaration is cleared instead, because the arbiter judges axes 4 and 6 only by `r8ok`.]
- The page shows the `nozzle_r8_parked` notice once per session.

**Status, 2026-11-03 (step S9b).** The abort hold is no longer the constant `ABORT_HOLD_S = 5.0`. `plc.abort_hold_ms` is read from `head-backend.json` by the server: missing gives 5000, an integer from 1 to 60000 gives that value, and any other value refuses the sidecar's start with a reason that names the key. The value is passed on the sidecar's command line as `--abort-hold-ms N`, and the sidecar holds it as an instance value. The refusals of this section are unchanged; S9b adds none. Entry: `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S9b).

### 3.5 Refusal texts (Persian first in the UI, English in the API and journal)

Each text names the check that blocked and what clears it, as the owner prefers.

| Code | English (API) | Persian (page) |
|---|---|---|
| `head_plc_no_blow` | Head PLC: no blow-off valve is fitted; the blow was not sent. Turn off "blow" for this run. | PLC هد شیر دمیدن هوا ندارد؛ فرمان دمیدن فرستاده نشد. گزینهٔ «دمیدن» را برای این اجرا خاموش کنید. |
| `head_plc_no_purge` | Head PLC: purge needs a blow-off valve, which is not fitted; nothing was sent. | پاک‌سازی نازل به شیر دمیدن هوا نیاز دارد که روی PLC هد نیست؛ هیچ فرمانی فرستاده نشد. |
| `head_plc_stop_no_blow_close` (stop record, informational) | Stop: no blow-close frames, because the head PLC has no blow-off valve. | توقف: فرمان بستن دمیدن هوا لازم نبود؛ PLC هد شیر دمیدن ندارد. |
| `lamp_no_driver` | Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. The lamp was not switched. | چراغ بالایی راه‌انداز ندارد: برد هد سازنده از کار افتاده و PLC هد خروجی چراغ ندارد. چراغ روشن یا خاموش نشد. |
| `head_scale_unset` | Head PLC scale not set (plc.z_pulses_per_mm / r_pulses_per_deg); no motion is sent. Set it in head-backend.json and restart. | مقیاس پالس محورهای Z و R برای PLC هد تنظیم نشده؛ هیچ حرکتی فرستاده نمی‌شود. آن را در head-backend.json تنظیم کنید و سرور را دوباره راه بیندازید. |
| `nozzle_not_on_plc` | Nozzle N is not on the head PLC (it drives nozzles 1 to 8). Change the plan to use nozzles 1 to 8. | نازل N روی PLC هد نیست (این PLC فقط نازل ۱ تا ۸ را می‌راند). برنامه را طوری تغییر دهید که فقط از نازل ۱ تا ۸ استفاده کند. |
| `nozzle_r8_parked` | Nozzles 5 and 7 are parked under the head PLC until bench test T15-14 resolves rule R8: no Z or R move and no place in a plan. Each Reset asks you to confirm by eye that they are at their top stop. | نازل ۵ و ۷ تا روشن شدن آزمون T15-14 (قاعدهٔ R8) زیر PLC هد پارک هستند: حرکت Z و R ندارند و در برنامهٔ تولید جا ندارند. هر ریست از شما می‌خواهد با چشم تأیید کنید که در بالاترین نقطه‌اند. |
| `head_plc_window` | Head PLC refused host-side: speed/acceleration outside INTERFACE 7.2. Correct plc.motion in head-backend.json. | سرعت یا شتاب بیرون از بازهٔ مجاز PLC هد است؛ فرمان فرستاده نشد. مقادیر plc.motion را در head-backend.json درست کنید. |
| `head_backend_refused` | Head backend refused: why. Head outputs and Arm are refused. Correct head-backend.json (or the gate) and restart. | انتخاب پشتیبان هد رد شد: دلیل. خروجی‌های هد و مسلح‌سازی ممکن نیست. فایل head-backend.json (یا فایل دروازه) را درست کنید و سرور را دوباره راه بیندازید. |
| `head_plc_busy_after_abort` | Head PLC: an axis still reports BUSY (an accepted move in flight); Reset waited 2 s and stopped. Wait for the move to finish, then press Reset again. | PLC هد: یک محور هنوز BUSY گزارش می‌کند (حرکتی پذیرفته‌شده در جریان است)؛ ریست ۲ ثانیه صبر کرد و متوقف شد. صبر کنید تا حرکت تمام شود، سپس دوباره ریست را بزنید. |
| `head_plc_hb_not_reaching` | Head PLC does not hear the heartbeat (its age is over the watchdog window), so it cannot be armed. Check the link, then press Reset. | PLC هد ضربان میزبان را دریافت نمی‌کند (عمر ضربان بیش از پنجرهٔ نگهبان است)، پس مسلح نمی‌شود. ارتباط را بررسی کنید و سپس ریست را بزنید. |
| `head_plc_config_mismatch` | Head PLC: the watchdog window read back after ARM differs from the one sent. The PLC was sent a stop. Check plc.* in head-backend.json, then press Reset. | PLC هد: پنجرهٔ نگهبانی که پس از مسلح‌سازی بازخوانی شد با مقدار فرستاده‌شده یکی نیست. فرمان توقف به PLC فرستاده شد. تنظیمات plc را در head-backend.json بررسی کنید و سپس ریست را بزنید. |
| `valve_policy_mismatch` | Head PLC: the vacuum-on-stop policy read back after ARM (D118) differs from plc.valve_policy_on_stop. The PLC was sent a stop. Correct the setting, then press Reset. | PLC هد: سیاست وکیوم هنگام توقف که پس از مسلح‌سازی بازخوانی شد (D118) با plc.valve_policy_on_stop یکی نیست. فرمان توقف به PLC فرستاده شد. تنظیم را درست کنید و سپس ریست را بزنید. |
| `head_plc_stop_leg_down` | Head PLC stop connection is down, so the machine was not armed: a stop could not reach the head. Check the PLC's network cable; arming works once the connection is back. | اتصال توقف PLC هد قطع است، پس دستگاه مسلح نشد: فرمان توقف به هد نمی‌رسید. کابل شبکهٔ PLC را بررسی کنید؛ وقتی اتصال برگشت، مسلح‌سازی ممکن است. |
| `head_plc_link_down` | Head PLC link is down (no fresh status for 300 ms); head commands are refused. Check the PLC's power and network cable, press "Reconnect head PLC", then Reset. | ارتباط با PLC هد قطع است (۳۰۰ میلی‌ثانیه وضعیت تازه نرسید)؛ فرمان‌های هد رد می‌شوند. برق و کابل شبکهٔ PLC را بررسی کنید، «اتصال دوباره به PLC هد» را بزنید و سپس ریست را. |
| `head_plc_contract` | Head PLC program does not match this software (magic/layout read: …); nothing is written to it. Load the ladder for layout 0x0195, or the software version that matches the PLC. | برنامهٔ PLC هد با این نرم‌افزار جور نیست (شناسهٔ خوانده‌شده: …)؛ چیزی روی آن نوشته نمی‌شود. برنامهٔ لدر layout 0x0195 را بارگذاری کنید یا نسخهٔ نرم‌افزاری را که با PLC جور است. |
| `head_plc_not_armed` | Head PLC is not armed: check. Nothing was enabled. Press Reset. | PLC هد مسلح نیست: علت. چیزی فعال نشد. ریست را بزنید. |
| `head_plc_restart_unacknowledged` | Head PLC restarted (BOOT_COUNT a→b): every Z count is unknown and held parts are presumed dropped. Press Reset and confirm the restart in its dialog. | PLC هد از نو راه‌اندازی شد (BOOT_COUNT از a به b): شمارش همهٔ Zها نامعلوم است و قطعه‌های روی نازل افتاده فرض می‌شوند. ریست را بزنید و راه‌اندازی دوباره را در پنجرهٔ آن تأیید کنید. |
| `head_plc_unresolved_command` | Head PLC command seq N (op) was never confirmed, and it may already have run. Reset first stops the PLC, then, if the PLC has not already taken that command, lets it take it under the stop latch, which refuses any motion. If the machine is armed, press Disarm first; then press Reset and confirm the command in its dialog. | فرمان شمارهٔ N (op) به PLC هد هرگز تأیید نشد و ممکن است پیش‌تر اجرا شده باشد. ریست ابتدا PLC را متوقف می‌کند و سپس، اگر PLC آن فرمان را هنوز مصرف نکرده باشد، می‌گذارد زیر قفل توقف مصرف شود، که هر حرکتی را رد می‌کند. اگر دستگاه مسلح است، ابتدا آن را از حالت مسلح خارج کنید؛ سپس ریست را بزنید و فرمان را در پنجرهٔ آن تأیید کنید. |
| `z_unknown_raise_cap` | Nozzle N height is unknown: only up moves of at most 2 mm each are allowed. Raise in steps, look, then declare it at the top in the Reset dialog. | ارتفاع نازل N معلوم نیست: فقط حرکت رو به بالا و هر بار حداکثر ۲ میلی‌متر مجاز است. کم‌کم بالا ببرید، نگاه کنید، و سپس در پنجرهٔ ریست اعلام کنید که در بالاترین نقطه است. [Corrected in place by the combined review fixes, group page, 2026-11-05 (item r1-65): the cap is `plc.z_unknown_raise_max_mm`, default 2 and configurable, and the server's English text carries the real figure. The page's Persian no longer names a number: it says each up move is at most the configured amount and that the number is in the English text below it. Pending the owner's native review.] |
| `nozzle_not_declared` | Stopped before the gantry moved: nozzle N has no known height (not raised to 0 by PLC count and not ticked). Look at it, tick it in the Reset dialog, and press Reset. | پیش از حرکت گانتری متوقف شد: ارتفاع نازل N معلوم نیست (با شمارش PLC به صفر نرسیده و تیک هم نخورده). به آن نگاه کنید، در پنجرهٔ ریست تیکش را بزنید و ریست را بزنید. |
| `head_plc_no_z_timing` | Z timing uses the vendor head board's reports and is not available with the head PLC. Nothing was moved. | اندازه‌گیری زمان Z به گزارش‌های برد هد سازنده نیاز دارد و با PLC هد در دسترس نیست. چیزی حرکت نکرد. |
| `head_plc_z_zero_use_reset` | With the head PLC, "nozzles are at the top" is declared in the Reset dialog, which sets the PLC count. Nothing was changed. | با PLC هد، «نازل‌ها در بالا هستند» در پنجرهٔ ریست اعلام می‌شود که شمارش PLC را تنظیم می‌کند. چیزی تغییر نکرد. |
| `head_plc_reconnect_busy` | Reconnect refused: a run is active (or paused) or the machine is armed. Stop or finish the run and disarm first. | اتصال دوباره رد شد: یک اجرای تولید فعال (یا متوقف موقت) است یا دستگاه مسلح است. ابتدا اجرا را متوقف یا تمام کنید و دستگاه را از حالت مسلح خارج کنید. |
| `gantry_token` | Gantry not moved: not every Z is at 0 by PLC count, or a Z command is queued. Wait for the Z command, or press Reset to raise and declare every nozzle. | گانتری حرکت نکرد: همهٔ Zها با شمارش PLC در بالا تأیید نشده‌اند یا فرمان Z در صف است. صبر کنید تا فرمان Z تمام شود، یا ریست را بزنید تا همهٔ نازل‌ها بالا بروند و اعلام شوند. |

[Added 2026-11-05 (combined review, item r1-8): the sentence "The PLC was sent a stop." in the two rows `head_plc_config_mismatch` and `valve_policy_mismatch` above is the table's fixed wording and is true only when the stop left this PC. The English refusal the arm sequence returns now says which of three things happened: the stop was sent, it was queued, or it did **not** leave this PC and the PLC may still be armed (use the E-stop). The Persian entries of these two codes still say that the stop command was sent in every case; a sentence that points at the English text is **pending the owner's native review** and is not written.]

**Status, 2026-11-03 (step S13).** [Written in place.] The Persian column of this table is in `REFUSAL_CODE_FA` in `webui/index.html` for every code of section 8.1 that had no entry, and for the codes that later steps emit and section 8.1 does not list (the S13 entry names them). The English column is the design's wording. It is not a check on the server: each refusal's English text is the one that the step which wrote the refusal chose, and S13 does not change it. A text above that differs from the server's is a difference of wording, not a defect that S13 found. `head_plc_stop_no_blow_close` has its Persian text and no emitter (`docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S13), departure 7 and open item 5). The Persian texts are pending the owner's native review.

### 3.6 Lamp: the server, camera_service.py, the page, test-leds.ps1

- **Server.** Set-Lamp (:7338) under `plc`: its head part (`upper`, `top`, or the head half of `both`) is refused with
  `lamp_no_driver` before the Get-BoardPortProblem check (:7347), and nothing goes to the head. The lower part
  (`lower`, `bottom`, the gantry half of `both`) is unchanged (gantry `10190q/k`).
- **camera_service.py.** `set_camera_light` (:522) sends `1025q/k` to `HEAD_IP:HEAD_PORT` (:60-61) itself.
  - It gains `head_backend_file()`, which returns the path from env `SMT_HEAD_BACKEND_FILE`. ~~The launcher sets that to
    the file the server uses;~~ [Corrected in place by the combined review fixes, group server, 2026-11-05 (item r1-37): that is false. No launcher sets
    the variable (`Launch-SMT-Studio.ps1` sets nothing), and the server ignores it: `webui-server.ps1` reads only the `head-backend.json` beside
    `machine-state.json`. The readers that honour the variable are `camera_service.py`, `test-leds.ps1` and the Rust console. With the variable unset,
    each reads the file beside its own program, which is the server's file only while they sit in one folder. A variable that names a plc-sim file
    for those readers while the server runs without one would make the server send head frames while the lamp is refused. Which reader should win, and
    whether the server should read the variable too, is awaiting the owner; nothing changes where any reader looks.] Without it, the path is beside the repo-root `machine-state.json`.
  - If the file says `plc`, the head part of the target (`upper`, `top`, or the head half of `both`) returns
    `{"ok": false, "code": "lamp_no_driver"}` and sends nothing to HEAD_IP. The lower or bottom part to GANTRY_IP is
    unchanged.
  - An unreadable file fails toward **not sending** the head part, with that code.
  - Vendor behaviour is unchanged when the file is absent.
  - [Written in place by the regression review fixes, group server, 2026-11-06 (report rank 23; `docs/SAFETY-RESIDUALS.md`, 2026-11-06 "regression review fixes: server").]
    `read_head_backend_is_vendor` now also refuses what the server refuses and Python's `json` accepts: the constants `NaN`, `Infinity` and `-Infinity`
    (`parse_constant` raises), an empty property name (`no_case_variant_names`), and nesting deeper than 1024 levels (`head_backend_nests_too_deep`, counted before
    the parse, because Python's own limit depends on its version). `strict=True` is stated. Each is a refusal, so the reading can only turn "vendor" into
    "not vendor", and a file the server resolves to `vendor-udp` reads vendor as before. The sample files that the server's `Resolve-HeadBackend` and this reading are
    both tested against are one table, `scripts/fixtures/head_backend_samples.json`, read by `scripts/test_head_backend_resolve.ps1` (section 12) and by
    `head-plc/host/test_head_camera_lamp.py`, so the two cannot drift. The table is verified under pwsh 7 only; Windows PowerShell 5.1's parser is not verified. [Corrected 2026-11-06 (re-review of fix chain 2, group server, item 5; `docs/SAFETY-RESIDUALS.md`, "re-review of fix chain 2: fixes, server"; the old words stay): **"the two cannot drift" was too wide, and it named two readers where the file has at least four that parse it with code of their own:** the resolver (`Read-HeadBackendRequest`), `camera_service.py`, `test-leds.ps1` (`Get-LedHeadSkipReason`) and the Rust console (`smt-link/src/head_backend.rs`). The table made two of them agree row for row. `test-leds.ps1` was not tested against it, and run over the 114 rows it then held (pwsh 7.4.14) it answered "vendor" for 23 that the server refuses (a bare `NaN`, `Infinity` or `-Infinity`; a number outside the JSON grammar; a raw control character in a string; a comment; a trailing comma; a single-quoted string; text after the object), so `test-leds.ps1 -Target upper` or `both` would have sent `1025q` or `1025k` to the head board for a file that the server had latched `refused`. Three more probes read vendor there as well: a soft hyphen (U+00AD) or a zero-width space (U+200B) inside `vendor-udp`, and a soft hyphen inside an unknown top-level key, because its `-ceq` and `-cnotcontains` are culture-sensitive under pwsh 7.4 and the server's comparisons are ordinal. `Get-LedHeadSkipReason` is now a third reader: it holds a nested copy of the server's `Test-HeadStrictObjectText` (it must be nested, because a test extracts the function by name and evaluates it alone), compares ordinally, and `scripts/test_head_plc_lamp.ps1` runs it over every row of the table (now 119: five rows were added for the ordinal class) and compares the body of the copy with the body of the original, so a change of the server's filter fails that test until the copy is brought along. The Rust console is still not a reader of the table (item 7 of the same re-review, the rust group's). A table makes a drift on the rows it holds fail a test; it does not merge the readers, and "cannot drift" holds for those rows and for the one function whose text is compared, not for the readers as such. Windows PowerShell 5.1 was not run for any of this: the text-level filter is the same code on every PowerShell, but the parser behind it is not, so a server and a script that run under different PowerShell versions can still differ on the rows the parser decides.] [Updated 2026-11-06 (re-review of fix chain 2, group rust, item 7; the old words stay): **the Rust console is now a reader of the table, for the direction that matters to a stop.** `smt-link/tests/head_backend_samples.rs` writes every row as a file in a scratch directory and reads it through `read_head_backend`, so the byte decoding, the size cap and the parse are in the path. A row marked `vendor: true` (a file the server resolves to `vendor-udp`) must never read as a PLC, and must read `VendorUdp`, except the rows named in the test as ones where the console is deliberately stricter, which must read `Unreadable`: one today, "a lone surrogate escape in a string" (index 16, counting from 0), whose reason must say that the escape is half of a surrogate pair and must not say "not valid JSON". The test pins that name, so a renamed row fails there and does not quietly unpin the exception; positive controls (the PLC documents of the table, in several encodings) keep the check from being satisfied by a reader that never says `Plc`. What the console does with a row marked `vendor: false` is not asserted: it is looser than the server there (it reads `head.backend` and nothing else, section 1.3), and that is recorded, not a defect of the test. The depth rows stay **outside** the table, for the reason this section gives (the readers' parsers differ on them and Windows PowerShell 5.1 was not run); the console's own boundary (127 levels read, 128 refused) is built in the Rust test, on both sides. "The two cannot drift" and the sentence before still hold only for the rows the table holds and the one function whose text is compared. Windows PowerShell 5.1 was not run, and the table is not edited by this change.]
- **The page.** The automatic lamp-on calls at `index.html` 7352, 7515, 11825 and 11863, the light op at 5426 and the
  toggle at 8155 receive the coded refusal.
  - An automatic lamp-on shows a sticky, non-modal notice **once per session**: "upper lamp: no driver (head PLC)". It
    is not a refusal dialog on every vision step.
  - The manual toggle shows the refusal.
  - Vision under `plc` therefore runs with the upper lamp dark. That is honest, and it is recorded as an open item for
    hamed (it affects G3, the target state).
- **test-leds.ps1** (repo root) sends `1025q/k` to 192.168.2.116:2000. Its first lines read `head-backend.json` and
  print "head backend is plc: upper lamp skipped". It keeps the gantry `10190` part. [Added in place 2026-11-06 (re-review of fix chain 2, group server, item 5): it reads the file as strictly as the server does. A file that the text-level check (a copy of `Test-HeadStrictObjectText`) or an ordinal comparison refuses prints "head-backend.json is present but is not a valid vendor-udp file: upper lamp skipped", the line it already printed for a file that is not valid, and sends nothing to the head board, even when the same file also says a PLC backend; a file that the server resolves to `vendor-udp` still reads vendor, row for row. Not changed: where the script looks for the file (`SMT_HEAD_BACKEND_FILE`, then beside the script; report r1-37 is awaiting the owner), its lower-lamp part and its output lines. A lamp is not a safety device, and the script's reading is a host check that may itself have failed.]

**Status, 2026-11-03 (step S13).** [Written in place.] All four parts are written, and the lamp is labelled pending decision 14 in the code. Departures, each in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S13): under `plc` the target `both` switches the gantry half and refuses the head half, with one added English sentence, because the text above says the lamp was not switched and that is false of `both`; `/api/camera/light` answers `success: false` and `ok: false` together; the page's notice is one sticky bar, not a toast; the script's decision is a function, `Get-LedHeadSkipReason`, that runs only when the script is run, so a test can load it without sending. Nothing here gives the upper lamp a driver: it stays dark under `plc` until G3, and vision measured with it dark is not vision measured with it lit.

---

## 4. Arming, reset and the Z datum

### 4.1 States the server keeps under `plc`, derived from `ST`, never assumed

**Readback conversion.**

- A PLC count is negative for down, in `plc.z_pulses_per_mm`. The host's `z_heights` is positive for down, in
  `$headCfg.z_pulses_per_mm`, and Test-NozzleBelievedDown (:6291) compares it with
  `z_travel_clear_mm × $headCfg.z_pulses_per_mm`.
- So: `z_heights["z_n"] = round(-count × $headCfg.z_pulses_per_mm / plc.z_pulses_per_mm)`, AwayFromZero.
- Example: a count of -3300 at a PLC scale of 100 is `z_heights` 3300 at a host scale of 100, which is 33 mm down.
- Storing the raw count would make every nozzle read "up". `test_head_plc_translate.ps1` pins the conversion with both
  signs and with unequal scales.

| Per nozzle n (axis a = n-1) | Definition |
|---|---|
| `z_homed` | COUNT_VALID(a), COUNT(a) = 0, not BUSY, no FAULT, `ST` fresh, not suspect |
| `z_known` | COUNT_VALID(a) and not suspect (any count) |
| `z_unhomed` | COUNT_VALID clear, or suspect |
| `z_pending` | a Z ticket of this nozzle in SUBMITTED, QUEUED, WRITING or ACKED |
| `abort_span[a]` | (S, T) of the ticket in flight when an abort cleared COUNT_VALID (§4.4) |
| `r8_declared` (n = 5, 7) | the current host-side "at top" declaration (§3.4) |

[Written in place by step S11e (`docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11e): `suspect` in this table is now modelled. It is one host-memory mask over the fitted nozzles that are not parked, with one cause per marked axis, in `headplc.ps1`. It is marked by a BOOT_COUNT change seen after the first status of the process, a link loss after the link had been up, a STOP_EPOCH advance seen with a Z move in WRITING or ACKED, a Z move ticket that ended LOST, and an E-stop proxy event. It is cleared only by a Reset declaration (a tick followed by an accepted `SET_COUNT 0` that the status confirms). `z_homed` also requires no move pending. `Test-HeadPlcCountValid` still answers the COUNT_VALID bit and takes an optional third argument, `unlessSuspect`, which the work gate passes. A server restart forgets the mark (`docs/SAFETY-RESIDUALS.md`, step S11e, residuals).]

**`head_needs_reset` under `plc` is narrowed.** It is set only when one of these holds:

- BOOT_COUNT (D115) changed since the last acknowledged restart;
- the contract check failed, or LAYOUT_ID changed;
- STATE is STOP_LATCHED or WDOG_TRIPPED, or FAULT is set.

It is **not** set because a nozzle is `z_unhomed`. Today a set `head_needs_reset` refuses every move at the top of
Move-NozzleZ (:6585) and in Get-HeadReachableRefusal (:6877). That would make the capped raise (§4.4) and
Invoke-RaiseNozzlesForMove unreachable. Instead:

- **The per-nozzle gate is on `z_unhomed`.** It allows only the capped up move (§4.4).
- **Get-HeadRebootedText** (:910) gets a `plc` version that names the cause: "the head PLC restarted (BOOT_COUNT a→b)",
  or "the head PLC has a latched stop (cause …)". Under `plc` it never mentions UDP 6666.
- **Resolve-RunRefusal** (`cycle.ps1:2085`) maps `head_needs_reset` to `head_rebooted` under `plc` **only** for the
  BOOT_COUNT case. A latched state maps to `head_plc_fault`, and the code-first mapping (§8.1) comes before both.
- While the server is disarmed, the PLC is normally watchdog-tripped (§7.1), so `head_needs_reset` reads true. That is
  harmless: Get-HeadOutputGate asks Get-ArmedRefusal first.

The page's `head_restarted` chip (`index.html:3247`) shows for the BOOT_COUNT case only. [Written in place by step S12b (`docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S12b): under a PLC backend the tick derives the flag from the newest ST and the link state (`Update-HeadPlcNeedsReset`, with the pure `Get-HeadPlcResetNeed`), the cause is kept in `$script:headPlcResetCause`, `Get-HeadRebootedText` has a plc branch that names it and never says UDP 6666, `Resolve-RunRefusal`, the preflight and the watch map `boot_count` to `head_rebooted`, `contract` to `head_plc_link` and `latched` or `fault` to `head_plc_fault`, and the chip shows for `boot_count` only. Two points differ from the text above: the baseline of "the last acknowledged restart" is the BOOT_COUNT of the first status read, because the acknowledge path (the Reset dialog and ACKRESTART, S11 item 6) is not written; and the route refusals keep the literal code `head_rebooted` with the plc text, because a new literal route code needs a Persian entry, which is step S13's.] [Written in place by step S11c (`docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11c): the acknowledge path exists. The baseline is still the BOOT_COUNT of the first status read. The Reset route's `restart_ack` reaches the sidecar as `ACKRESTART` inside the arm sequence, and the acknowledged value (`$script:headPlcBootAck`) moves to that BOOT_COUNT only when the sidecar answers the verb. `head_needs_reset` clears for the `boot_count` cause only when the acknowledged value equals the BOOT_COUNT of the newest status. The page's dialog that shows the restart line is step S11d.]

### 4.2 The arm sequence and the Invoke-HeadInit replacement (HOME is reserved)

**Why the order matters.** The PLC's watchdog runs **in every state, from the first scan** (`head-plc/INTERFACE.md`
§5.2). A heartbeat that resumes does nothing: only CLEAR_FAULT clears WDOG_TRIPPED, and CLEAR_FAULT and ARM are refused
with HOST_SILENT while the heartbeat's age is over the window. ACTIVE_WDOG_MS (D117) and ACTIVE_VALVE_POLICY (D118) are
**latched at ARM** (`head-plc/INTERFACE.md` §2, D117/D118, and §4.5, ARM). So the beat must reach the PLC **before**
CLEAR_FAULT, and the readback must come **after** ARM.

The work is split in two, so that the vendor order of the Reset route stays exactly as pinned:

- **Reset → rx check → `$resetArmedHere = $true` → Invoke-Arm → homing route → Invoke-HeadInit → sweep.**
- `scripts/test_board_reports.ps1` (13) pins the first part (:739, :741). The homing route calls Invoke-HeadInit before
  the sweep at :10476.

**`Invoke-HeadPlcArm`** (plc only). Invoke-Arm (:2697) calls it **first in its body**, behind the inline backend test,
so the Reset route and the ARM button both reach it. [Written in place by step S11c: `Invoke-HeadPlcArm` is in `headplc.ps1` and `Invoke-Arm` calls it first. Departures from the text below are listed in `docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11c: the ST line carries `awdog`, the CFG watchdog window is a constant, the Reset window closes in a `finally` on every path until step S11d, a stop served inside the sequence is refused as `head_plc_not_armed`, and the ARM route answers with the refusal's own code.] "First" matters: Invoke-Arm's first lines release the feeder halt
(:2700) and the door halt (:2702) and set `armed` (:2703). If the PLC sequence refuses, none of those has happened, so
a refused arm releases nothing.

**A STOP served inside the sequence.** Every wait below serves the stop (Wait-HeadPlcTicket → Test-StopRequested). The
sequence reads the server's stop generation before step 2 and again after every wait. If it moved, the sequence ends at
once with nothing armed and no further write queued, and Invoke-Arm returns without arming. The stop that was served
has already fired every leg. Its own `Fire()` in step 5.1 moves the generation like any stop. The sequence takes its
baseline again immediately after that `Fire()` returns, before it waits for the verdict, so any other stop during that
wait still ends it.

1. **Preconditions.** LINK up, contract OK, #3 up (`head_plc_stop_leg_down` otherwise), sidecar running, and
   `plc.z_pulses_per_mm` set (`head_scale_unset` otherwise), so no CFG line is built without a scale.
2. **Open the Reset window**: `LEASE resetwin=1`. It is exempt from beat condition 4 and capped at 60 s (§7.1). From
   here HOST_HB beats while the PLC is still latched.
3. **Wait, bounded at 2 s and serving the stop**, until ST shows both:
   - HOST_HB_AGE (D116) < ACTIVE_WDOG_MS (D117), meaning the beat reaches the PLC (`head_plc_hb_not_reaching`
     otherwise);
   - BUSY = 0 on every axis, meaning no accepted move is in flight (`head_plc_busy_after_abort` otherwise). This does
     not show run-on (§3.4).
4. **Read STOP_EPOCH e** from that fresh ST.
5. **Resolve and acknowledge**, before any CLEAR_FAULT:
   - A lost SEQ from a sidecar restart is reported first (§2.3).
   - **An unresolved command** (the sidecar's `UNRESOLVED` line, §2.3):
     - From the **ARM button**, refuse with `head_plc_unresolved_command` ("press Reset", with Disarm first if the
       machine is armed, §3.5).
     - From the **Reset route**, only when the request's `stale_ack` names the SEQ the sidecar reports now in its
       `UNRESOLVED` line; otherwise refuse the same way, naming the SEQ. If the server has seen an UNRESOLVED_COMMAND
       refusal but no `UNRESOLVED` line, the Reset route refuses as if `stale_ack` did not match (fail closed), until
       the next `UNRESOLVED` line arrives. Then, for the Reset route:
     1. `Fire()` (reason `resolve_stale`).
     2. When the verdict is ACKNOWLEDGED: `STOPACK fire= epoch=`, then `RESOLVE`. plc_link's `resolve_stale()`
        drives the old SEQ into the latched PLC. For a SEQ left by a previous sidecar, plc_link holds no record, so
        `RESOLVE` re-drives nothing. Its commit word is already in the PLC, and a scanning PLC consumes MB_SEQ =
        next(ACK_SEQ) at its next scan (`head-plc/INTERFACE.md` §4.1 rule 4). Steps 1 and 3 already needed a
        scanning PLC, so by this stop the PLC has taken that SEQ outside this stop's latch, and it may have run.
        How the sidecar clears such a SEQ, and what outcome it reports, is open (§11.1), to be recorded before S11
        merges. Until then the sequence refuses with `head_plc_unresolved_command`, and Reset cannot clear such a
        SEQ. [Superseded in place by step S11b: the sidecar side is written as decision 22, option A (pending). RESOLVE for a SEQ left by a previous sidecar waits for the PLC's own consume (`not_consumed` until then), reports the SEQ consumed with an unknown outcome, and clears it ~~only when the request names that SEQ~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 35): that was false. A RESOLVE that carries `seq=` must name the SEQ held (else `seq_mismatch`), and a RESOLVE with no `seq=` clears it too. The clearing rule is not changed; whether to require `seq=` is part of decision 22 and awaits the owner.] The arm sequence that sends it is step S11c, so this refusal stands until then.] [Written in place by step S11c: the Reset route sends it, as option A defines it (pending decision 22). `RESOLVE seq=S` for a SEQ the PLC has not yet consumed is `not_consumed`, which the sequence reports as `head_plc_unresolved_command` and does not retry.]
     3. Re-read e.
     4. Without ACKNOWLEDGED, refuse with `head_plc_unresolved_command`.
   - **REHOME_REQUIRED (the PLC restarted):**
     - `ACKRESTART boot=` is sent only when the Reset dialog carried the operator's confirmation.
     - From the ARM button, refuse with `head_plc_restart_unacknowledged`, which says to press Reset.
   - **A latched FAULT** (FAULT set, or STOP_CAUSE = FAULT, for example PULSE_ENGINE. In the best-estimate build its
     reason sits in the private word D1100+a, which the contract does not carry and the host does not read):
     - From the **ARM button**, refuse with `head_plc_not_armed`, naming the fault code (FAULT_CODE, D106) and the axis
       (AXIS_FAULT_MASK D120, AX_STATUS[a].ERR), and "press Reset". The ARM button never clears a FAULT
       (reset≠fault-clear, ARCH axiom). It clears only the designed rest state (WATCHDOG) and a stop of ours (STOP_REQ).
     - From the **Reset route**, the dialog has shown the fault (§4.3), and pressing Reset is the operator's act that
       clears it, through step 6, **only when** the request's `fault_seen` names the fault ST shows now. Without it, or
       for a different fault, the Reset stops with the same refusal, naming the fault now latched.
6. **`CLEAR_FAULT(e)`** (`plc_link.clear_fault(epoch)`). Wait for ACKED (accepted).
   - On NOT_RESET (STOP_EPOCH moved), re-read e and retry once.
   - CLEAR_FAULT does **not** restore COUNT_VALID.
7. **`write_config(ArmConfig)`**: the watchdog, valve policy (§6.6), `CFG_Z_LIMIT_LO` (§1.1) and the speed ceilings. [Step S14: the valve-policy word of the CFG line is the code that `Get-HeadPlcResolvedValvePolicy` answers (hold 0, drop 1). The CFG line itself is not built yet.] [Written in place by step S11c: the CFG line is built by a pure function from the plc block, the S14 policy word and the in-memory `z_max_down_mm`, and the sequence stops before ARM unless the link worker reports that the block write returned.]
   Wait for the link worker's result (the `RES` to its `CFG` line, §2.3). The write has no SEQ, so it has no ACKED
   state: the result is that the block write returned, or that it was refused because a stop moved the link worker's
   generation after it received the CFG line (§2.4). Unless the link worker reports that the block write returned (`plc_link.write_config` returned
   True), the sequence stops before ARM with `head_plc_not_armed`, naming the config write, and sends no ARM. ARM
   (step 8) verifies CFG_CHECK and the range and CAP checks, and refuses with CONFIG_INVALID otherwise. It then latches
   the values, and step 9 reads back the two that the PLC reports as in force, ACTIVE_WDOG_MS and
   ACTIVE_VALVE_POLICY. That is why a failed write stops the sequence: it may have landed in full, in part (the
   contract treats a torn block write as possible: `head-plc/INTERFACE.md` §4.2 leaves block-write atomicity with
   respect to the scan UNKNOWN, CLONE-DEPENDENT, §4.3 calls the check word a torn-write guard, and the mock's `tear`
   applies part of a write before it drops the connection) or not at all, because a transport error after the PLC
   applied the request looks the same as one before it, so D144-D158 may still hold older words. ARM's
   CONFIG_INVALID check covers only the check word, the ranges and the CAPs, so ARM
   would latch an older valid config, and step 9 does not read back CFG_Z_LIMIT_LO or the speed ceilings.
8. **`ARM`.** Wait for ACKED and ST STATE = armed. Record `armgen = stopgen`, so beat condition 4 holds from here.
9. **Read back ACTIVE_WDOG_MS and ACTIVE_VALVE_POLICY**, now latched by ARM. [Step S14 writes the valve-policy half of this check as a pure function, `Test-HeadPlcValvePolicyReadback`, which answers `valve_policy_mismatch` for a mismatch and also for a status that is missing, stale or not ARMED. The sequence that calls it is not written (S11, open).] [Written in place by step S11c: `Invoke-HeadPlcArm` calls it, and compares ACTIVE_WDOG_MS (the ST word `awdog`) with the window it sent.]
   - On a mismatch, call `Fire()` (STOP_REQ on #3) and refuse with `head_plc_config_mismatch` or
     `valve_policy_mismatch`.
10. **Close the Reset window** when called from the ARM button. When called from the Reset route, the window stays open
    until Invoke-HeadInitPlc ends, and a `finally` closes it either way. [Written in place by step S11d: a successful arm from the Reset route (source `reset`) leaves the window open, `Invoke-HeadInitPlc` closes it in its `finally`, and the request loop closes it after the batch of requests if it is still open. The sidecar's 60 s cap is the backstop. This reverses departure 3 of step S11c.]

**Invoke-Arm under `plc`** (see Appendix A, "The ARM button under `plc`"):

- It prints `ARMED - head, feeders and conveyor live` only when ST shows the PLC armed.
- If Invoke-HeadPlcArm refuses, Invoke-Arm enables nothing, leaves `$script:armRefusal` set to the coded refusal, and
  the ARM route answers `head_plc_not_armed`, naming the check and its remedy (§3.5).
- **The Reset route reads that refusal first.** Today, right after Invoke-Arm, the route answers "Reset armed the
  machine but the gantry is not live" whenever `gantry_enabled` is false (:10400-10404). After a refused PLC arm that
  sentence would be false. So under `plc` one check goes between Invoke-Arm and that line: when `$script:armRefusal`
  is set, the route answers "Reset stopped before anything moved: the head PLC was not armed: <check>. Nothing was
  enabled." with the refusal's code, and goes no further. The check sits **after** Invoke-Arm, so the pinned order
  (rx check, `$resetArmedHere = $true`, Invoke-Arm) is untouched.
- If the gantry half fails afterwards, the existing failure path disables only the drives this arm enabled, and **the
  head PLC stays armed**, exactly as Invoke-Arm's own comment has it for the vendor head (:2713-2716: "the head, the
  feeders and the conveyor stay armed by design"). The message names both halves. The beat continues by condition 3.
  Z-down stays refused while the gantry is not live (§5.2 items 1 to 3), so an armed head with a dead gantry can raise,
  rotate and hold a part, and nothing more.
- **When the Reset route skips Invoke-Arm.** The route calls Invoke-Arm only when the machine is not armed or the
  gantry is not live (:10396). An armed server with a live gantry and a PLC that is not armed should not persist,
  because a PLC self-stop while armed enters the safe state, which disarms (§2.8). If it is seen anyway,
  Invoke-HeadInitPlc's step 1 refuses with `head_plc_not_armed` ("press Disarm, then Reset") before any write.
  The same holds for an unresolved command while the server is armed and the gantry live: the resolve runs only
  inside the arm sequence (step 5), which the route skips, so Invoke-HeadInitPlc's step 1 refuses with
  `head_plc_unresolved_command` ("press Disarm, then Reset and confirm the command") before any write. After a
  Disarm, the Reset route runs Invoke-Arm, and step 5 resolves the command, except a SEQ left by a previous
  sidecar, which step 5 refuses (open, §11.1).

**`Invoke-HeadInitPlc`** (plc only). It is Invoke-HeadInit's early branch (:1937), called from the homing route
(:10476), which the Reset route continues into, and from `/api/head/z-home` (:10852).

- **Where the branch sits.** After the rx check (:1941-1942) and the `Get-HeadBoardProblem` line (:1943-1944, which
  dispatches to Get-HeadPlcProblem under `plc`), and before `$since` and the first `Send-Head-Udp`. The 6666 refusal
  is therefore kept (§4.6), and test_board_reports (13)'s pin, rx check before the first `Send-Head-Udp`, holds.
- **No synthesised reports.** `docs/HEAD-PLC.md` §4.6 says to synthesise the head reports Invoke-HeadInit waits for.
  The branch does not: a synthesised z1 to zN report would claim a home-sensor event that no sensor made (residual 13),
  and the PLC's own status and tickets carry what the server needs. A PLC restart reaches the server as the sidecar's
  HL1 `RESTART` line (§2.3). S0 records the deviation.
- Every step is a queued write with its own ticket, and every wait serves the stop and renews the lease. A STOP served
  inside a wait ends the sequence as in Invoke-HeadPlcArm.

1. **The PLC must be armed** (ST), and the sidecar must report no unresolved command (the `UNRESOLVED` line of §2.3).
   Otherwise return `head_plc_not_armed`, or `head_plc_unresolved_command` ("press Disarm, then Reset and confirm the
   command") before any write. Invoke-Arm should have armed it.
2. **Auto-raise.** One `MOVE_ABS 0` over every `z_known` nozzle with COUNT ≠ 0, with bits 4 and 6 masked out. Wait for
   DONE, serving the stop, bounded by the longest commanded travel in counts at the clamped CFG speed and acceleration
   plus a margin not yet chosen (PROPOSAL to be set in S11 and recorded in §2.5 before S11 merges; not the 1500 ms
   route default). A nozzle whose DONE has not arrived when the bound runs out stays not homed, so it is listed in
   `undeclared`, and the result says the wait timed out.
3. **Assisted raise**, only when `plc.abort_run_on_max_mm` is set (§4.4), and refused while the abort hold of §3.4 is
   in force.
4. **Declarations from the dialog.** One `SET_COUNT 0` over the ticked nozzles (never bits 4 or 6). The parked nozzles'
   declaration is recorded host-side (§3.4). Journal `head.reset_declared` (which nozzles, and who).
5. **Valves.** One masked VALVE_SET that clears every bit except kept nozzles (`Get-HeadResetKeptNozzles` :1900, under
   `head_reset_keeps_held`). The belief follows VALVE_STATE, and `Resolve-RunAfterHeadReset` is called per cleared
   nozzle, as today.
   [Written in place by step S14b (`docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S14b)): under the `drop` policy the list of kept nozzles is empty whatever `cycle.json` says, so the one masked VALVE_SET covers every effective nozzle and `Get-HeadResetKeptNozzles` is not asked; the belief and the held list follow the VALVE_STATE readback exactly as above. Under `hold` nothing changes. `drop` is refused at startup unless `gates.G3` is `pass` (pending decision 12), so it cannot run on this machine.]
6. **Close the Reset window.**
7. **The result** carries `ok`, the `z_homed` list and `undeclared`: every fitted, non-parked nozzle still `z_unhomed`,
   plus a parked nozzle without a current declaration.

[Written in place by step S11d (`docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11d): `Invoke-HeadInitPlc` is in `headplc.ps1` and `Invoke-HeadInit` calls it behind the backend test. Departures from the text above: (a) the auto-raise margin is 2000 ms (§2.5); (b) a count above 0 is never raised (a move to 0 would go down) and is listed undeclared; (c) a refusal of the sequence also carries `undeclared`, and the routes stop on a refusal's own code before any gantry MOVE; (d) a tick declares only a nozzle whose COUNT_VALID is clear when the declaration is sent, and a ticked nozzle that has a valid count is raised by count or left undeclared, with the journal row saying which; (e) the parked pair is one flag, declared by `r8_look=1` or by both nozzles ticked; (f) the valve write is read back from VALVE_STATE and `Resolve-RunAfterHeadReset` is called only for a nozzle whose bit reads 0; (g) the answers are held in an init call stamped with the request number, and a call from an earlier request is not used. `suspect` is not modelled until step S11e, so a suspect nozzle is treated as known.] [Superseded in place by step S11e, for the last sentence of the note above: `suspect` is modelled, and a suspect nozzle is no longer treated as known. The auto-raise is for `z_known` nozzles only, so a suspect nozzle is not raised by count; it is listed unknown and undeclared, and the dialog asks for a tick on it. A tick on it sends `SET_COUNT 0` although its COUNT_VALID is set, then clears the mark once the status shows a valid count of 0, re-sends `SUSPECT`, and waits for a status whose `suspect=` word no longer carries the bit. A tick that is refused, or that the status does not confirm, clears nothing and leaves the nozzle undeclared. `head.reset_declared` gains `suspect_cleared`.]

Under `plc`, the homing route reads `undeclared` right after Invoke-HeadInit returns. If it is not empty, the route
stops **before any gantry MOVE** with `nozzle_not_declared`, which names each nozzle and says what clears it (look,
tick, Reset). The 6666 refusals before it are kept (§4.6).

`/api/head/z-home` (:10852) carries none of the dialog's answers, so Invoke-HeadInitPlc runs it as "nothing ticked,
nothing confirmed" (§4.3). The route then reads `undeclared` exactly as the homing route does, and refuses with
`nozzle_not_declared` when it is not empty.

### 4.3 One-button Reset, preserved

The operator still presses **one** Reset button. The dialog before it is extended, not split. The order is the vendor
order of §4.2: the PLC arm sequence runs inside Invoke-Arm, before the gantry is enabled, and the raise and declare
sequence runs inside Invoke-HeadInit, before the sweep.

- **Last stop.** It shows `$script:lastStop.legs` (§6) and STOP_EPOCH, for example:
  "Last stop: ZMC acknowledged; gantry board sent, not confirmed; head PLC acknowledged (epoch 12)".
- **PLC restart.** When BOOT_COUNT changed, one confirmation:
  "The head PLC restarted: counts are unknown and held parts are presumed dropped"
  (`PLC هد از نو راه‌اندازی شد: شمارش‌ها نامعلوم‌اند و قطعه‌های روی نازل افتاده فرض می‌شوند`).
  That confirmation is what sends `ACKRESTART`.
- **An unconfirmed command**, when the sidecar reports one (`unresolved` in `/api/status.head_plc`, §8.1), gets one
  line: "Command seq N (op) was never confirmed, and it may already have run: Reset stops the PLC first, then, if the
  PLC has not already taken that command, lets it take it under the stop latch." While the machine is armed with the
  gantry live, the line also says to press Disarm first, because the Reset route then skips the arm sequence that
  resolves it (§4.2). It carries one confirmation, as the restart line does: "I have read command seq N (op); it may
  already have run; if it has not, Reset lets the PLC take it under the stop latch, and a DISARM, a valve-off or a
  SET_COUNT still takes effect"
  (`فرمان شمارهٔ N (op) را خواندم؛ ممکن است پیش‌تر اجرا شده باشد؛ اگر نشده، ریست می‌گذارد PLC آن را زیر قفل توقف مصرف کند، و DISARM، خاموش کردن یک شیر یا SET_COUNT همچنان اثر می‌کند`).
  Only that confirmation sends `stale_ack`.
  - Why the line and its confirmation say the command may already have run: plc_link's own `UNCONFIRMED` event says
    "The SEQ may still be consumed", so even for a command plc_link holds, the PLC may take it before Reset's stop;
    and a SEQ that a previous sidecar left written but not consumed is taken at the PLC's next scan, before the PLC
    arm sequence can stop the PLC (§2.3, §4.2 step 5). Reset does not clear that second case: the arm sequence
    refuses with `head_plc_unresolved_command`, and how the sidecar clears it is open (§11.1).
- **Auto-raise (graft A).** Every nozzle that is `z_known` with COUNT ≠ 0 gets `MOVE_ABS 0`. The list is shown:
  "Nozzles 1, 3 will be raised to 0 by PLC count."
- **Assisted raise.** Shown only when `plc.abort_run_on_max_mm` is set: "raised by up to X mm; not homed" (§4.4).
- **A single named tick** covers every nozzle left `z_unhomed`, plus the parked nozzles 5 and 7:
  "I have looked: nozzles 2, 6 are at their top stop" (`نگاه کردم: نازل ۲ و ۶ در بالاترین نقطه هستند`).
  - It expands to per-nozzle ticks if the operator wants to declare only some.
  - A ticked nozzle gets `SET_COUNT 0`. A ticked parked nozzle gets the host-side declaration only.
  - **An unticked nozzle stops the Reset before any gantry MOVE**, with `nozzle_not_declared` naming it. The dialog
    says so beside the tick: the sweep cannot run with a nozzle of unknown height, because the gantry token would never
    be granted.
- **A latched FAULT**, when there is one, gets one line naming the fault code and the axis, and for PULSE_ENGINE "read
  D(1100+a) in GX Works2 for the reason (best-estimate build only)", as `head-plc/tools/plc_bench.py` does:
  "Reset clears this fault." That line is what makes Reset, and not the ARM button, the act that clears a FAULT
  (§4.2, step 5).

**How the answers reach the server.** The dialog reads its content from `/api/status.head_plc`. Its answers travel on
the Reset request itself, as query parameters of `POST /api/datum/reset`:

- `declared=<n:n:…>`, the ticked nozzles;
- `r8_look=1`, the look at parked nozzles 5 and 7;
- `restart_ack=<boot>`, the BOOT_COUNT the dialog showed;
- `stale_ack=<seq>`, the SEQ the operator confirmed;
- `fault_seen=<code>`, the fault the dialog showed.

The server checks each one against ST **at the moment of use**, not against what the page believed:

- a `restart_ack` for a different BOOT_COUNT, a `stale_ack` for a different SEQ, or a `fault_seen` for a different
  fault, is not honoured, and the Reset stops with the same refusal it would give without it, naming the new value;
- a declared nozzle that has a valid count by then is raised by count (auto-raise) instead, and the journal row says so.

A Reset with no answers (the operator console, an older page, a script) behaves as "nothing ticked, nothing
confirmed". Under `vendor-udp` the parameters are ignored, so the vendor route is unchanged.

[Written in place by the combined review fixes, group page (`docs/SAFETY-RESIDUALS.md`, 2026-11-05), for three items of this section. **Item r1-60:** the dialog always shows, armed or not, the vendor Reset confirm's own sentences that the gantry goes to the rear-right corner sensors and stops on Home and that a hand belongs on the E-Stop, word for word, and a line that a nozzle goes up only by the PLC's count (a command to the PLC, not a measurement); the vendor's clause that every nozzle goes up on its own sensor is not carried, because there is no home sensor under a PLC (decision 15). **Item r1-61:** a `head_plc` block whose `st_fresh` or `link_up` is not true is shown as no status at all (the dialog's "the PLC state is not available" text, no tick to give), because every nozzle row of such a block reads COUNT_VALID clear. **Item r1-64:** the unconfirmed-command line says what Reset does with the command (`REFUSAL_CODE_FA.head_plc_unresolved_command`'s own sentence), says to Disarm first when the machine is armed with the gantry live (that entry's other sentence), and its tick is this section's Persian sentence above with the command's number and operation. Pending the owner's native review. The Reset flow, the one button and the number of confirmations are unchanged.] [Written in place by step S11d: the dialog is on the page (`webui/index.html`) and reads a subset of `/api/status.head_plc` (the last stop's legs, BOOT_COUNT and the acknowledged value, the unconfirmed command, the latched fault, per-nozzle COUNT_VALID and count, the nozzles the auto-raise will raise, the nozzles left unknown, the parked pair and its declaration, and whether the assisted raise is offered). The full block of §8.1 is not written. The Persian labels are pending the owner's native review. `declared` and `r8_look` travel on the Reset request beside `restart_ack`, `stale_ack` and `fault_seen`; each is checked against ST when it is used.] [Corrected in place 2026-11-06 (regression review fixes: docs, rank 16): the reason given above for item r1-61 ("every nozzle row of such a block reads COUNT_VALID clear") is true and is not all of it. A block whose `st_fresh` is false also carries no restart and no fault (the server sets them only from a fresh ST), so nothing of those was hidden; what the dialog does not show for such a block is the unconfirmed-command line (host-side, needs no fresh ST) and the valve-policy line (host-side). The server's refusal for a status that is not fresh, `head_plc_link_down`, does not mention an unconfirmed command either. r1-61 is kept as implemented; whether to show the unconfirmed-command line read-only for a stale status, or the report's red line, is the owner's (`docs/SAFETY-RESIDUALS.md`, "regression review fixes: docs").]

### 4.4 Up moves with an unknown count

- **Manual.** `/api/head/z` and z-to under `plc` on a `z_unhomed` nozzle accept only up moves, each capped at
  `plc.z_unknown_raise_max_mm` (2 mm), sent as MOVE_REL.
  - The per-nozzle gate of §4.1 allows them. `head_needs_reset` does not block them unless the PLC itself is latched,
    and then MOVE_REL is refused by the PLC anyway.
  - While COUNT_VALID is clear (after an abort or a boot), the PLC applies **no** limit check to these moves, so the
    host cap is the only bound. Larger requests are refused with `z_unknown_raise_cap`.
  - A nozzle that is `z_unhomed` only because it is **suspect** (§4.5) still has COUNT_VALID set on the PLC (residual
    10). The PLC then checks count + delta against [CFG_Z_LIMIT_LO, CFG_Z_LIMIT_HI] (`head-plc/INTERFACE.md` §4.5,
    MOVE_REL) and refuses with LIMIT (30) any raise that would end above CFG_Z_LIMIT_HI (0). From count 0 no manual
    raise is possible, and that nozzle goes under the Reset tick (§4.3).
  - [Written in place by step S11e: this is now what the code does. A suspect nozzle gets only a capped `MOVE_REL` up from the manual routes and never a `MOVE_ABS`, and the PLC's own LIMIT refusal stands behind the host's cap. The Reset tick is the way out (§4.3).]
- **Assisted. UNKNOWN until T8.** For an aborted move from S to T (both ≤ 0, 0 at the top):
  - A stop short of the target leaves the real position p between S and T.
  - **Run-on continues in the move's direction.** For an aborted **down** move it goes further down, past nothing above
    S, so p ≤ S = max(S,T). For an aborted **up** move it goes toward T, so p ≤ T = max(S,T) holds **only if run-on
    never passes the move's end**.
  - `mock_plc` models exactly that ("never past the end of the move"). It is an idealisation, and run-on is
    clone-dependent (T8).
  - **The margin.** `margin = plc.abort_run_on_max_mm × plc.z_pulses_per_mm`, where `abort_run_on_max_mm` is the
    largest distance an axis was measured to travel after an abort (T8). It bounds any overshoot past the move's end,
    so for every aborted move `p ≤ max(S,T) + margin`. (For a down move the overshoot is downward, so `p ≤ S` holds even
    without it.)
  - **The raise** is `abs(max(S,T)) - margin`. It ends at `p + abs(max(S,T)) - margin ≤ max(S,T) + margin +
    abs(max(S,T)) - margin = 0`. So it never commands the carriage past the top stop, whatever the run-on was, up to the
    measured margin.
  - When `abs(max(S,T)) ≤ margin`, the raise would be zero or negative, and **no assisted raise is offered**. The nozzle
    goes under the tick.
  - While the margin is `null`, **the assisted raise is not offered** at all. The nozzle goes under the tick, and the
    manual capped raise stays available.
  - [Written in place by step S11d: `Invoke-HeadInitPlc` offers the assisted raise only when `plc.abort_run_on_max_mm` is a positive number, and it is `null` on this machine. The abort span (S, T) is recorded when a `MOVE_ABS` on a Z axis is submitted (the count it started from, when COUNT_VALID was set and nothing was pending on the axis, and its target), and the newest ACKED such ticket on an axis whose COUNT_VALID is clear is the span; a span that is not known means no assisted raise. The raise is `abs(max(S,T)) - margin` counts, sent as `MOVE_REL` upward, and refused inside the abort hold, which the server judges from the time it first saw the current STOP_EPOCH (the sidecar's `why=abort_hold` is the second line). The nozzle stays `z_unhomed`. Tested against the fake sidecar's abort model, which is the author's.]
  - It is still not homing. The nozzle stays `z_unhomed` until the tick, because its real position after the raise is
    known only to lie at or below 0, by up to the aborted move's span plus the margin.
  - `test_head_plc_reset.ps1` aborts an **up** move with `--inject run_on_ms` and asserts the bound with and without a
    margin.
    [Corrected by the combined review fix, report item g1-50 (2026-11-05): the sentence above was not true. `test_head_plc_reset.ps1` has no `run_on_ms` case and no PowerShell test starts the mock with `--inject run_on_ms`. What is written is `scripts/test_head_plc_init.ps1` section (G3), against the fake sidecar: its `Set-HeadPlcSimRunOn` keeps a moving axis BUSY past its profile (the fake's counterpart of the mock's `run_on_ms`; it is not busy-after-an-abort, because INTERFACE.md section 5.1 says an aborted axis reads BUSY = 0, DONE = 0, ABORTED = 1 and COUNT_VALID = 0, and the fake now does the same), and the auto-raise's timeout (`timed_out` set, the nozzle undeclared, the Reset window closed, `timed_out` in the `head.reset_declared` row) and the assisted raise's wait bound are asserted with the bound met and with it missed, each with a mutant. NOT written: an aborted **up** move that runs on, read against the mock's carriage, so "the raise of `abs(max(S,T)) - margin` never commands the carriage past 0" is shown for the planner by value (section (G) of the same file) and not against a moving carriage.]
- **The operator console's allZUp** (`operator-console.html:540-547`, 12 × `steps=-2000`) is capped by the server under
  `plc`: each request over the cap is refused. The page uses the effective nozzle count from `/api/machine` (§8.2).

### 4.5 Belief after an abort, and the E-stop proxy

**After any stop or abort** (ours, the watchdog, a fault, or a PLC boot):

- Every axis with a ticket in `WRITING` or `ACKED` that had not reached DONE gets `abort_span = (S, T)` and is believed
  `unknown`. Under `plc`, unknown is believed **down** (§5.4).
- Queued tickets are DROPPED.
- Idle axes keep their counts, because the contract keeps COUNT_VALID on idle axes.

**The E-stop proxy** (residual 10, G0(a) and G0(b)):

- **What triggers it.** These events are the server's only signs that motor power may have gone:
  - axis alarm (:9230);
  - Y2 unlinked (:9222);
  - ZMC lost (:9276);
  - ZMC not answering (:9312);
  - ZMC program restarted (:9359).
- The proxy is keyed on **the event itself**, detected in Invoke-Supervision and Sync-Hardware-State, **whatever
  `gantry.zmc_lost_stops` says**. It does not depend on a safe state running. The server sees these events only where
  it checks for them: a ZMC loss and a ZMC that stops answering whatever the flag says, but only while the machine is
  armed, has a datum set or has the gantry enabled (`webui-server.ps1:9528-9532`), or when a route runs
  Sync-Hardware-State; an axis alarm or a Y2 unlink only while the gantry is enabled (`webui-server.ps1:9217-9218`);
  and a ZMC program restart only while a datum is set or while armed with `gantry.zmc_lost_stops` true
  (`webui-server.ps1:9343`). With the flag false and no datum (a ZMC loss or a ZMC that stops answering clears the
  datum when the gantry was enabled), a restart marks nothing, and an event that is not seen marks nothing.
- **What it does.** Until G0(a) and G0(b) have both been answered by measurement, and for as long as either answer is
  yes, it marks **every fitted Z** suspect (`SUSPECT axes=…`), not only those with a ticket in flight.
  - An idle Z keeps COUNT_VALID through a stop. If unpowered carriages fall, its count of 0 would be a lie, and the
    token would be granted over a fallen nozzle.
  - A suspect axis is `z_unhomed`, with `abort_span` from its ticket if it had one, and it goes through §4.3.
  - Parked nozzles lose their declaration.
- **With `gantry.zmc_lost_stops = false`**, no safe state runs on a ZMC loss (:9254, :9310, :9357; hamed's decision,
  `docs/SAFETY-RESIDUALS.md` 2026-10-21 step 9). Under `plc`:
  - The head PLC **stays armed and beating**.
  - The proxy still marks every fitted Z suspect. Only capped up moves are possible, and only from a count below
    CFG_Z_LIMIT_HI: a suspect nozzle at count 0 keeps COUNT_VALID, and the PLC refuses its raise with LIMIT (§4.4).
  - Z-down is refused twice over: by `z_unhomed`, and by `z_down_no_gantry_state` while the ZMC is gone.
  - Valves and R stay available, so a held part stays held.
  - The gantry cannot move without a ZMC.
  - The recommendation (§12.19) is to keep `zmc_lost_stops = true` under `plc`.
- This is a proxy, and it is labelled as one. Mapping the E-stop to an input is hamed's decision (§12.8).
  - [Written in place by step S11e (`docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11e): the proxy is `Note-HeadPlcEStopEvent`, called by ~~seven~~ six [corrected in the code commit of step S11e: six, two in `Test-GantryHealth` and four in `Sync-Hardware-State`; the count of seven was this entry's own miscount, and the code and its test say six] one-line guarded calls in `webui-server.ps1`: `Test-GantryHealth` (`y2_unlinked`, `axis_alarm`) and `Sync-Hardware-State` (`zmc_lost` in both of its branches, `zmc_not_answering`, `zmc_restarted`). Each call stands before the safe state is entered, is keyed on the event and not on `gantry.zmc_lost_stops`, does no I/O, and is caught at the call. Nothing switches the proxy off: G0(a) and G0(b) cannot be recorded in the gate file until decision 12 is decided. The suspect state is sent to the sidecar as `SUSPECT axes=...` and read back from `ST`. Departures, stated in the SAFETY-RESIDUALS entry: the parked pair is cleared of its declaration rather than marked; the first link-up of a process is not a link loss; the mark lives in host memory only.] [Written in place by the combined review fixes, group server, 2026-11-05 (item g1-5): **the coverage of the proxy, stated.** The six calls above do not cover homing. The homing search's own failure paths now call it too, three more calls in `webui-server.ps1` (nine in all, each voided and each before the safe state): `Stop-HomingSearch` (event `homing_search_failed`: the ZMC stopped answering, a fast approach ran out or timed out, a settle timed out), `Wait-HomeEdge` (event `homing_creep_ended`: the creep ended off its sensor) and `Invoke-GantryHome` (event `homing_axis_alarm`: the AXISSTATUS alarm that ends a search). They are called under the same rule as the six: behind the plc-sim / plc-bench test, no I/O, caught at the call. What is **not** covered: an operator STOP during homing (it is not an E-stop event and marks nothing); an E-stop pressed while the machine is not armed and not live, and any later event that leaves the ZMC answering and raises no alarm inside a function that is running (item g1-18, residual 10's known gap, recorded and not closed: "an event that is not seen marks nothing"). **Over-marking:** a search that ends because a sensor is stuck looks the same as one that ends because the motors lost power, so such a failure also marks the Z axes suspect and clears the parked pair's declaration, and the next Reset asks for the declaration again (awaiting the owner; it adds no gate to a Reset that succeeds). The mark is a guess about an event and not a reading of the E-stop. Not a safety function; the standing residuals hold.]

### 4.6 Recovery paths

- **Watchdog trip while armed:** STOP_CAUSE = WATCHDOG (4). Step-HeadPlcLink or the tick enters the safe state
  `head_plc_watchdog` (§2.8). ARM or Reset re-arms through §4.2, and the dialog names the cause.
- **Watchdog trip while disarmed:** the rest state. Nothing happens until ARM or Reset.
- **PULSE_ENGINE or another fault while armed:** safe state `head_plc_fault`, with the fault code and the axis (the
  reason is not on the contract).
- **PLC boot** (BOOT_COUNT changed): safe state `head_plc_fault` if armed. Every COUNT_VALID is clear, so Reset with the
  restart confirmation and the tick.
- **Link lost and back:** Reset. The contract check runs again at open.
- **The 6666 refusals under `plc`** (Reset :10389, homing :10455, head init :1941-1942 through
  `Get-BoardRxRefusalParts`) are **kept**, and reworded to name the gantry board's reports. Removing them would remove a
  safety check, which needs hamed's decision.

### 4.7 Routes that touch the Z belief directly

- **`/api/head/z-zero-here`** (:10677). It is ungated today: it sets every `z_heights` to 0 and sets `z_homed` with no
  PLC write. Under `plc` it is **refused** with `head_plc_z_zero_use_reset`, which points to the Reset tick. The host
  belief therefore can never diverge from the PLC count. The alternative, routing it to SET_COUNT when armed, is
  §12.20.
- **`/api/head/z-timing`** (:10701) waits for vendor `z,<pulses>,s` reports on UDP 6666. Under `plc` it is refused with
  `head_plc_no_z_timing`.
- **Get-NozzleWorkGate** (:4130) reads `z_state.busy_until_ms` and `unconfirmed`. Under `plc` it also refuses
  (`nozzle_moving`) while the nozzle is `z_pending`, and (`nozzle_unconfirmed`) while it is `z_unhomed`. A height is
  never recorded from a nozzle whose ticket is still open. [Written in place by step S11e: "while it is `z_unhomed`" now includes a suspect nozzle. `Get-NozzleWorkGate` asks `Test-HeadPlcCountValid` with `unlessSuspect` and refuses a suspect nozzle with `nozzle_unconfirmed` and a text that names the cause. The gap that the S11 addendum and the S11d entry state ("the gate passes it until the suspect state exists") ends here.]

---

## 5. Interlocks

### 5.1 (a) No gantry motion unless every Z reads up and no Z command is queued or in flight

**The token.** The sidecar arbitrates the G (gantry) and Z tokens under **one lock**, because it alone sees both the Z
queue and the PLC status. It grants `G` only when all of these hold:

- `ST` is fresh (§2.5);
- the contract is OK and the lease is fresh;
- every fitted, **non-parked** nozzle is `z_homed` (COUNT_VALID, COUNT = 0, not BUSY, no FAULT, not suspect);
- every parked nozzle (5, 7) has a current declaration (§3.4), which the server passes on as part of the lease
  (`r8ok=1`);
- no Z item is QUEUED, WRITING or ACKED-but-not-DONE;
- no Z token is outstanding.

Each grant increments `gepoch`.

**Two ways to ask, so that the executor never waits.**

- **`Request-GantryToken`** (routes only). It refuses locally, without a round trip, if any server-side pending-Z ticket
  exists. Otherwise it sends `TOK want=G` and waits up to 300 ms. Its loop calls Test-StopRequested, which serves the
  door and renews the lease. It returns the `gantry_token` refusal (§3.5).
- **`Step-GantryTokenRequest`** (the executor; also used by Invoke-GantryMoveCommand). It never waits.
  - It returns `held` when the server holds G.
  - It returns `pending` when a `TOK` is out, sending one if none is out.
  - It returns `denied` when the last answer was DENY.
  - The cycle's gantry op calls it on each step. It calls Start-GantryMoveTo (`cycle.ps1:2452`) only on `held`, and
    stays current on `pending`.
  - On `denied`, it retries until `token_wait_ms` (1000 ms; DENY is normal while a raise's DONE has not yet reached ST),
    then refuses with `gantry_token`, which Resolve-RunRefusal maps to a fault.
- **Invoke-GantryMoveCommand** (:7017-7023) under `plc` calls only `Test-GantryTokenHeld`. If G is not held, it returns
  the coded `gantry_token` refusal at once. It never calls Request-GantryToken, so the cycle's path
  Step-Run → Start-GantryMoveTo → Invoke-GantryMoveCommand never reaches Test-StopRequested.
- `test_cycle_sim.ps1`'s call-graph pins (:226-260) gain a rule: Step-Run reaches no Test-StopRequested,
  Step-HeadPlcLink, Request-GantryToken or `Wait-*`. The walk leaves out every statement block of Start-GantryMoveTo
  whose condition names `$raiseFirst`. Those blocks hold Invoke-RaiseNozzlesForMove (its loop calls
  Test-StopRequested, :6437) and the /api/moveto Request-GantryToken call, and the cycle never takes them. The same
  test asserts that every call of Start-GantryMoveTo inside Step-Run's call graph (today only Invoke-RunOp,
  `cycle.ps1:2452`) passes no fourth positional argument and no `-raiseFirst`, so leaving those blocks out cannot hide
  a real path.

**Entry sites** (12 raw MOVE sites, plus gantry-board init). Under `plc` only, each one is preceded by
Request-GantryToken in its route and **followed by a check of `$script:zmcLast.refused`** after each `Zmc-Exec "MOVE…"`:

- Invoke-GantryMoveCommand (:7018), which Start-GantryMoveTo (:7058-7139) and its callers use. Every route that
  reaches it calls Request-GantryToken first (for `/api/moveto`, after its raise; see below), and a static test
  enumerates those routes from the call graph.
- On `/api/moveto` (:10015, the only caller that sets Start-GantryMoveTo's `$raiseFirst`; the raise line is at :7085),
  Start-GantryMoveTo calls Request-GantryToken whenever `$raiseFirst` is set, right after the raise line (:7085) and
  its `if ($why)` refusal (:7086). When a raise ran, the call comes after Invoke-RaiseNozzlesForMove and the re-check
  of Get-NozzleTravelProblem. It is also made when no raise was needed. In both cases it comes before the first
  profile write and Invoke-GantryMoveCommand. Called earlier, it would be denied while a nozzle is down, and a held G
  would refuse the raise's `want=Z`. The cycle (`cycle.ps1:2452`) and the feeder visit (:5055) call
  Start-GantryMoveTo without `$raiseFirst`, so the executor still never waits. The static route test counts this call
  as that route's request.
- Exit-HomeSensor (:8133) and Invoke-GantryHome (:8289, :8314). On a token denial, Exit-HomeSensor returns the
  gantry_token text as a string (its caller at :8275-8276 wraps it in `@{ err = }`), and Invoke-GantryHome returns
  `@{ err = <gantry_token text> }`, both **before any wait**, so homing does not run into Wait-HomeEdge and report a
  misleading "edge not found".
- Jog (:9989, :9993). A refused MOVE answers `gantry_token`, not success.
- Park (:10048, :10060). A refused MOVE answers `gantry_token` before Wait-GantryServingStop.
- The stop position after homing (:10541, :10543). A refused MOVE enters `homing_failed` with the token text.
- The bottom camera (:11786, :11791). A refused MOVE answers `gantry_token` before the wait, the light and the Z.
- `/api/gantry-board/init` (:11146), below.

**Lock-Gantry's `CONNECT(ratio, 1)` (:2553) is not an entry point and is not under the backstop.**

- It is a gear link, not a positioning move: Y2 follows Y1 only while Y1 moves, and Lock-Gantry refuses while
  `?IDLE(1) ≠ -1` (:2550).
- Putting it under the token would have deadlocked one-button Reset. Invoke-Arm → Enable-Drives (:2517) →
  Lock-Gantry needs CONNECT, at a time when no Z is homed yet.
- It would also have reached inside the stop core: Disable-Drives (:2595) relinks right after the stop revoked G.
- And it would have broken Sync-Hardware-State's relink (:9370), Try-ConnectZmc (:707) and Set-GantryCounters
  (:7494). In `plc-t13` Y2 would never link at all.
- Tests assert, under `plc`, that Invoke-Stop makes **no** token request, and that the `safe_state` record still lists
  the relink commands (`BASE(2)`, `AXIS_MODE=0`, `CLUTCH_RATE=1000000`, `CONNECT(…)`).

**The backstop in Zmc-Exec** (:726-756). It is active only under `plc`, through the inline backend test, and it sits
before the dll call at :742:

- If the command matches
  `(?i)\b(MOVE\w*|VMOVE|FORWARD|REVERSE|DATUM|CONNPATH|CAMBOX|CAM|MOVELINK|MOVESLINK|MHELICAL|MSPHERICAL|ADDAX)\s*\(`
  and `$script:gantryToken.held` is false:
  - it does not call the dll;
  - it sets `$script:zmcLastRc = $null` and
    `$script:zmcLast = @{cmd=$cmd; rc=$null; ms=0.0; refused='gantry_token'}`;
  - it returns `$null`.
- If the command matches and the token **is** held, it stamps `$script:gantryLastMoveMs`.
- The pattern does **not** match `CONNECT(` (a test asserts it), `DATUM_IN=-1` (:2492, an assignment) or `?IDLE(0)`.
- A verb outside the list is not caught, and neither is a listed verb written with a prefix: `SINGLE_MOVE(` does not
  match, because `\b` does not fall between `_` and `M`. Of the motion verbs, the server sends only `MOVE(` today, and
  the relink's `CONNECT(` is left out on purpose (above).
- Invoke-GantryMoveCommand checks `.refused` **first** and returns the coded `gantry_token` refusal, not "ZMC refused
  MOVE". `Resolve-RunRefusal` maps the code before its text patterns (§8.1).
- The non-literal callers (:2425 profile writes, :2464 BASE, :6964 reads, :8356 restore) send no motion verb. A test
  asserts that the pattern does not match any of their command forms.

**`/api/gantry-board/init`** sends the vendor X/Y parameter frames (10666r, 5111333S, …, 10187k). Under `plc`:

- it needs the token;
- it is **refused while `$controllerConnected`**. The ZMC owns X/Y, and `docs/HARDWARE-FINDINGS.md` §12.1's rewiring
  hazard means a stale datagram to `:1000` commands an axis the ZMC also commands.

**Feeders, conveyor, clamp, rail.** These are gantry-board outputs, not gantry motion. Under `plc` they use the
**strict** belief (§5.4) in their existing nozzle-down checks:

- Get-NozzleDownBoardRefusal (:6526) uses Get-BelievedDownNozzles, which uses Test-NozzleBelievedDown.
- Under `plc`, Test-NozzleBelievedDown returns true for a nozzle that is `z_unhomed`, or `z_pending` with either its old
  or its target height below clear, or `z_known` below clear.
- A nozzle whose Z-down is queued or in flight therefore blocks a feeder stroke or a board move from the moment it is
  submitted, as Move-NozzleZ's write at send does today.

**Release.**

- **The tick's `Update-GantryTokenRelease`** releases G when all of these hold:
  - `gantryTarget` is clear (Invoke-GantryArrivalCheck :7205 has run);
  - `Test-AxesIdle` (:2735, axes 0 and 1) is true;
  - `?LINK_AXIS(2) = 1`;
  - `?VP_SPEED(2) = 0` (**UNKNOWN** whether a still follower reads 0; a bench check);
  - `now − gantryLastMoveMs ≥ gantry_settle_ms` (150).
- **Routes call `Release-GantryTokenIfSettled`** after their arrival wait. It checks the same conditions, and waits at
  most `gantry_settle_ms` for the settle time, serving the stop.
  - Park and the stop position after homing call it. `/api/jog` (:9920) and `/api/moveto` (:10004) have no arrival
    wait, so their G is released by the tick's `Update-GantryTokenRelease`.
  - So does the bottom camera, between its wait (:11799) and its Z-down (:11824). Without it, Z-down item 6 below would
    always refuse that route, because the tick never runs inside one request.
- The server clears its local `held` **before** sending `REL`, so no MOVE passes the backstop after a release.

### 5.2 (b) No Z down unless the ZMC is idle on axes 0, 1 and 2 and no gantry move is queued or awaiting arrival

A Z move with a downward component means either `MOVE_ABS` to a target below the current count, or `MOVE_REL` with a
negative delta. It needs **all** of these, checked by the server immediately before submit:

1. `$controllerConnected`.
   - In `plc-sim` CI tests, machine_sim's ZMC stand-in provides it. machine_sim also sets `$script:zmcSimulated`, so
     this is not machine evidence (§1.5, items 1 and 3).
   - In `plc-bench`, there is no ZMC, so the server refuses every Z-down (`z_down_no_gantry_state`), and a bench Z-down
     goes through `plc_bench.py` (§1.4, §12.18).
2. `Test-AxesIdle`: `?IDLE(0)` and `?IDLE(1)`.
3. Axis 2: `?LINK_AXIS(2) = 1` and `?VP_SPEED(2) = 0`. `?IDLE(2)` is unusable while Y2 follows: "its CONNECT is itself a
   running move" (:2735-2741).
4. `gantryTarget` is null.
5. `now − gantryLastMoveMs ≥ gantry_settle_ms`. "An axis can read idle before its move has begun" (:6931-6933).
6. No G token held and no `TOK want=G` pending.
7. R of the same nozzle is not BUSY.
8. The nozzle is not `z_unhomed` and not parked.
9. Then the server submits `REQ … want=Z`. The arbiter grants the Z token **atomically on receipt**, or refuses with
   `RES st=REFUSED why=token`. There is no separate TOK round trip. The server registers `pendingZ[a] = ticket` at
   submit.

The existing Get-NozzleZDownRefusal (:6493, code `z_down_gantry_moving`) becomes the vendor half. Under `plc`, items 3
to 9 are added, and ~~its `steps ≤ 0` early return is replaced by the direction test above~~ [Corrected in place by the
combined review fixes, group server, 2026-11-05 (item r1-50): that is not what the code does. `Move-NozzleZPlc` runs the
gate (`Get-NozzleZDownTokenRefusal`, items 3 to 9) when the host's `steps` is greater than zero, the sign the vendor path
also reads as a move down, and not on the direction of the `MOVE_ABS` or `MOVE_REL` that `New-HeadPlcZMoveOp` builds. The
op is built from the same `steps` (target = the host's height + `steps`), so its direction is that sign, except while the
host's height and the PLC's count differ, which the count readback corrects at every tick; in that window a move could be
gated on the step count and not on the op's own direction. The `steps ≤ 0` early return of the vendor's `Get-NozzleZDownRefusal` is still there, for the vendor
half. The header comment of the S9b block, which said a Z down is refused with `gantry_token` until step S10, is rewritten:
that refusal was replaced by the gate in S10b. Not a safety function; the standing residuals hold.] [Corrected again in place by the regression review fixes, group headplc, 2026-11-06 (rank 1): the sentence above, that the gate runs on the sign of the host's `steps` and not on the op's own direction, was the code until that fix and is no longer: `Move-NozzleZPlc` still runs the gate first when `steps` is greater than zero, and now also runs it, once the op is built and before anything is recorded or submitted, when the request is up by sign but the op descends (a `MOVE_ABS` whose first delta is below zero, or whose host target is deeper than the host's recorded height for that nozzle). So the gate keys on the union of the request's sign and the built op's descent. Not a safety function; the standing residuals hold.]

**Other decisions:**

- **Z up:** no gantry condition. Up is the safe direction. It is bounded by the limit 0, or by §4.4. It still carries
  `want=Z`, which the arbiter refuses while G is held. While G is held every Z is at 0, so there is no up move to make.
- **R:** allowed when armed, including during gantry moves (it does not change Z), except for item 7's coupling. It is
  refused on parked nozzles.
- **Valves:** allowed when armed, including during gantry moves (a held part must stay held). VALVE-ON is refused when
  the lease is stale (§3.4).

### 5.3 (c) Closing the gap between queue time and dispatch time

| Gap | How it is closed |
|---|---|
| Z queued, then the gantry granted before the Z is written | G is never granted while any Z item is queued or in flight (one lock in the sidecar). |
| Gantry granted, then a Z submitted | A Z REQ arriving while G is held or pending is REFUSED at receipt (`why=token`). The server also refuses locally while `held`. |
| The server checks idle, then the gantry moves before dispatch | The gantry can only move while holding G (backstop). HL1 is one ordered stream, so a `TOK want=G` sent after a `REQ want=Z` is judged after it, and is denied while the Z is in flight. At dispatch, the sidecar re-checks that the item's Z token and `gepoch` are current. |
| A stop between submit and dispatch | `Fire()` sends the UDP nudge **before** the STOP_REQ bytes, and the generation moves when the sidecar reads it. That is send order, not receipt order: a write already dispatched on #1 can still reach the PLC before or after STOP_REQ, and the latch aborts or refuses only some of those writes (§6.3). So H15 is not met: until the sidecar has read a stop signal (the nudge or, if the nudge is lost, HL1 `STOPPED` or an observed STOP_EPOCH advance), and for any write it has already started, a command issued before the stop can still reach the PLC after it, over a window wider than the microseconds H15 states (a departure from H15, §12.16). HL1 `STOPPED` and an observed STOP_EPOCH advance move it too, if the nudge is lost. Dispatch checks the generation, and the PLC refuses anything that moves under STOP_LATCHED. |
| A lease lost between submit and dispatch | Dispatch refuses MOVE and VALVE-ON when the lease is stale. |
| A `TOK` while G is already held | [Written in place by the combined review fixes, group sidecar, 2026-11-05 (item 5, an investigation).] `GantryArbiter.grant()` used to answer GRANT to any `TOK` while G was held, without looking. It now runs the same refusals as a first grant (link, fresh status, lease, fault, queued or in-flight Z, R8, every Z up), answers DENY on a refusal, and keeps G as it was. It does not revoke G: a revoke would release it without the server's idle attestation. G is kept across a link drop and across a PLC restart, so a Z `SET_COUNT` that names a Z axis is refused `why=token` until a stop runs; whether to revoke G on a link loss or a PLC restart is awaiting the owner (recommended: decide it with decision 16). |
| The server's belief in G and the arbiter's `held` differ | [Written in place by the combined review fixes, group sidecar, 2026-11-05 (item 22 of the report).] The model checker now keeps the server's belief (`tok_gepoch`) apart from the arbiter's `held`, and a gantry start needs the server's belief. Two interleavings it found are stated as gaps, not closed. (1) A `TOK` granted while a stop the server ran is still unread by the sidecar (the nudge was lost and the STOP_EPOCH not yet read, up to one status poll) is revoked, silently, when the sidecar reads the epoch, and the server keeps believing it holds G; the server's stop core drops its belief at the stop, so this needs a route that asks for G inside that window, and none is known to. The model records that it finds it (`GAP_TOK_AFTER_UNREAD_STOP`). (2) A PLC power-on (counts invalid, fault set, no stop) is not seen until the next STATUS: a grant, first or repeated, is judged on a snapshot up to 300 ms old, and a server that holds G when the PLC loses power can start a gantry move before its next STATUS shows the new BOOT_COUNT (it then stops, `head_plc_fault`). No sidecar rule closes that latency. |
| An axis still running on after an abort, at dispatch | Not visible through the contract. Dispatch holds moves on aborted axes (§3.4). |
| A queued write and a door stop at the same time | The door's `Fire()` sends the same nudge first. The model checker includes the door stop (below). |

**Proof in tests:**

- **`head-plc/host/test_head_arb_model.py`.** A model checker over interleavings.
  - **The alphabet:**
    - submit Z (up and down) and dispatch;
    - DONE;
    - TOK G and grant;
    - gantry MOVE, arrival, the settle tick and REL;
    - the main-thread stop and **the door stop**, each with the nudge delivered or lost;
    - an observed STOP_EPOCH advance;
    - link drop, lease loss, and the lease renewed inside a wait;
    - BUSY run-on, with the hardware busy flag modelled separately from D119 (which a stop clears).
  - It covers 2 nozzles at depth 10.
  - **It explores states, not sequences.** It runs breadth-first search with a visited set over a canonical state hash
    (the arbiter's state, the fake PLC, the fake gantry and the generation), plus partial-order reduction for letters
    that commute (two submits on different axes). That replaces roughly 6e12 raw sequences (the 19 letters above, each
    variant counted separately, to depth 10, before duplication per nozzle).
  - It prints the states explored and the time taken. The test **fails if it exceeds its budget**: 120 s, well inside
    run_ps_tests' 300 s per file. The budget is measured on CI and recorded in the test.
  - It drives the **real** arbiter class from `head_link_service.py` with a fake clock.
  - **Invariants:**
    - **I1:** no state in which the gantry is moving and either some non-parked Z is not `z_homed` or a Z item is in
      flight.
    - **I2:** no Z-down dispatch unless the gantry is still and settled with G unheld.
    - **I3:** no dispatch on an axis with D119 set, and none on an aborted axis inside its hold.
    - **I4:** no write is dispatched after a stop (main or door) whose nudge was delivered, and no write after the
      STOP_EPOCH advance was observed.
    - [Written in place by the combined review fixes, group sidecar, 2026-11-05 (item 22 of the report): the model keeps the server's belief in G apart from the arbiter's `held`, and gains the letters SERVER_RESET (the server forgets its grant), PLC_POR (the PLC loses power: counts invalid, fault set, no stop), PLC_HOME, LEASE_EXPIRE, LEASE_RENEW with `r8ok` varying, and a suspect mark on axis 0. A gantry start needs the server's belief, and I1 reads the live PLC state. **I7:** the server never believes it holds G when the arbiter does not. **I8:** a GRANT is never answered while a first-grant refusal holds, held or not. Mutant M13 puts the old behaviour of item 5 back (a `TOK` while G is held answers GRANT unexamined) and the search must kill it, which it does. The state counts and times are in the addendum of `docs/SAFETY-RESIDUALS.md` (2026-11-05, sidecar). To keep the search inside its budget the full alphabet is searched at 2 Z submissions per path and the earlier S10 alphabet at 3. The two gaps the search found are in the table above (the `TOK` after an unread stop, and a PLC power-on inside the snapshot's 300 ms or while the server holds G); neither is closed.]
- **Mutation-kill.** Eleven named mutants, each removing one guard:
  - the queued-Z check in grant;
  - the in-flight check;
  - the token check at REQ receipt;
  - the gepoch check at dispatch;
  - the generation check;
  - the STOP_EPOCH generation bump;
  - the lease check;
  - the BUSY check;
  - the abort hold;
  - release-before-REL;
  - the R8 mask.

  Each must produce a counterexample. A mutant that survives fails the test. [Superseded in place by the step S10 status in section 10, and departure 9 of the step S10 entry in `docs/SAFETY-RESIDUALS.md`: the gepoch check at dispatch (M4) is not killable alone: the grant's own checks make it implied (departure 9). M5, the stop-generation check at dispatch, is implied in the same way by the ledger's emptying at each stop and the queue's drop (departure 12). The eleven mutants are killed alone except M4 and M5; M12, the snapshot kept across a stop, is an extra mutant for departure 11.]
- **`scripts/test_head_plc_interlock.ps1`.** Against a fake sidecar (a loopback TCP stub that scripts its replies) and a
  fake `ZMC_Execute`, it asserts **order**:
  - no MOVE reaches the fake dll before GRANT;
  - no Z REQ leaves before the idle and settle checks;
  - each of the 12 MOVE sites plus gantry-board init is preceded by Request-GantryToken (routes) or
    Step-GantryTokenRequest (the executor), and followed by a `.refused` check (a static check through
    `Get-ServerFunctionText`);
  - the backstop refuses a bare MOVE when no token is held, and does not match `CONNECT(`.

### 5.4 (d) Honest labelling of what is still a belief

| UI or API label | What it actually is |
|---|---|
| "Z at 0 by PLC count (not measured)" (`با شمارش PLC، اندازه‌گیری نشده`) | The PLC's commanded pulse count. Open loop, no encoder. |
| "Z declared at top by operator" (`اعلام‌شده توسط اپراتور`) | A person's look, recorded in `head.reset_declared`. For parked nozzles, no PLC count exists at all. |
| "Gantry still (ZMC idle flags + settle; Y2 speed read UNKNOWN)" | Controller flags plus a timer. Racking is undetected. |
| "Head PLC acknowledged the stop" | STOP_LATCHED read back. It does not mean the axes stopped, because run-on is clone-dependent. |
| "Gantry board: sent, not confirmed" | The datagram left this PC. The board acknowledges nothing. |
| "Vacuum open (PLC VALVE_STATE)" | The PLC's output word. Not a vacuum reading. A pending VALVE-ON already counts as open. |
| "Z moving: believed at the deeper of old and target" | A Z ticket between SUBMITTED and DONE. |
| "Z unknown: believed down" | **Strict belief under `plc`**: unknown is believed down. This **reverses** the vendor rule at :6288-6289 (unknown believed up), and only under `plc`. It is a strengthening. |

---

## 6. The three-way stop with per-leg outcomes

### 6.1 Legs and outcomes

| Leg | ACKNOWLEDGED | SENT NOT CONFIRMED | NOT SENT |
|---|---|---|---|
| ZMC | `RAPIDSTOP(2)` rc = 0 **and** `WDOG=0` rc = 0. rc = 0 means the ZMC executed the commands, not that axes stopped. | either call made with rc ≠ 0 or `$null` (timeout) | ZMC not connected, or the door (which cannot reach the ZMC) |
| Gantry board | never; it acknowledges nothing | **every** frame of the leg (feeders, 101n, 102n, 106r) left this PC | any frame did not leave. The list is recorded. |
| Head, vendor | never | 106r and the blow closes all left | any did not leave |
| Head, PLC | the H12 verdict on #3: STOP_LATCHED, STOP_REQ = 0, STOP_REQ_COUNT ≥ 1, and (acked ≥ 1 or the count moved from `_door_count_seen`), by the rule of `plc_link._stop_readback`, applied to `Fire()`'s single write and the keeper's resend if any (§6.3) | the write went out on #3, or was coalesced into the keeper's pending write (§6.3), but no verdict arrived within ack_wait × (resend + 1) | #3 down, or a send error |

`New-StopLegs` (in `webui-server.ps1`, so the vendor path never needs headplc.ps1) returns:

```
@{ zmc=@{st;why}; gantry=@{st;why;unsent=@()}; head=@{st;why;verdict_ms;coalesced}; acknowledged=<0..3>; total=3; backend }
```

- The most possible today is **1 of 3** on `vendor-udp` and **2 of 3** on `plc`.
- This is the model of "a stop accepted by two of three controllers" that residual 8 says nothing had.
  *(Written in place by step S15: a Rust counterpart of this table, `smt_contract::stop_legs::StopLegs`, with the three legs, the three outcomes `Acknowledged`, `SentNotConfirmed` and `NotSent`, an `acknowledged()` and a `sent()` count, and a total of 3. It refuses an `Acknowledged` gantry board leg at construction, because the gantry board acknowledges nothing. So far only the Rust console uses it, and it fills the motion-controller leg as `NotSent` because the console has no ZMC link. It does not replace `New-StopLegs`, and the two are not checked against each other. Residual 8 is not closed by it.)*

### 6.2 Ordering

**Invoke-Stop** (:8616-8670), with the default `$stopOrder = 'boards_first'` (:8471):

0. Clear `gantryTarget`, Set-StopHalts (:8508). Unchanged.
1. **New: `Invoke-HeadPlcStopFire`** (plc only; inline backend test plus function-drive guard). It calls the C#
   `Fire(reason)`, which sends the UDP `STOPPED` nudge to the sidecar and then the STOP_REQ write on #3. Neither send
   blocks (§6.3). It then sends HL1 `STOPPED gen` non-blocking (§2.3). A WOULDBLOCK there is recorded as HL1 loss and
   never waited out.
2. RAPIDSTOP if `zmc_first`. Unchanged.
3. Send-StopBoardFrames (:8530): feeders, then the head frames (vendor only; under `plc` they are recorded as
   not-applicable), then gantry 101n, 102n, 106r.
4. Disable-Drives (:2579): RAPIDSTOP(2), Add-StopFrame, 300 ms, WDOG=0, then the Y2 relink through Lock-Gantry.
   - **New:** the rcs are captured into the record, additively.
   - The relink's CONNECT is not under the backstop (§5.1), so the stop core makes no token request and calls no
     Test-StopRequested.
5. State, `$script:lastStop` (now with `legs`), journal `safe_state` with `data.legs`.

**Ordering rationale.** The PLC leg goes first in **both** orders because it cannot block. It is a pre-built Modbus write
on an already-connected, non-blocking socket. The ZMC and the vendor boards follow, unchanged in order and content, so
the vendor golden capture is unchanged.

**Other entry points:**

- **Stop-HomingSearch** (:8602): Fire first, then its Send-StopBoardFrames.
- **The door** (Invoke-SentinelDoor :8769): **Fire before `$s.lock` is taken.** A main thread holding the lock cannot
  delay the head leg, and the nudge leaves before the STOP_REQ bytes, as from the main thread. Then the gantry frames
  in order. The head frames are skipped by the explicit backend branch (§3.1).
- **Software stop** (Invoke-SoftwareStop :7715-7758) under `plc`. **Both texts are built from the legs**, so NOT SENT
  shows as NOT SENT. The English `machineState.last` is:

  `SOFTWARE STOP (head PLC): head PLC stop request <ACKNOWLEDGED (latch read back, not motion stopped) | SENT, NOT CONFIRMED | NOT SENT (<why>)> on its own connection; stop frames to the gantry board (101n, 102n, 106r), `
  followed by the vendor's own ZMC clause (`then RAPIDSTOP(2) and WDOG=0 to the ZMC. ` or
  `and nothing to the ZMC, which is not connected. `), then the vendor's NOT SENT clause
  (`NOT SENT (this PC could not send them): … . `), then **word for word**:
  `WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving.`

  - The head verdict is usually still pending when the text is built, so it says `SENT, NOT CONFIRMED`. The banner and
    `/api/status.stop_legs` update when the verdict arrives.
  - `not_reached` stays `head Z lifts and rotations`, with the note
    `(head PLC: <leg outcome>; a latch read back is not motion stopped)`.
  - `frames_not_sent` lists unsent gantry frames, and an unsent head leg as `STOP_REQ head PLC`.

  [Corrected 2026-11-05 (combined review, item g1-32): the word is `SENT NOT CONFIRMED`, **without the comma**, on every surface: the server's lines and `stop_legs`, the page's `STOP_LEG_FA` keys, and the Rust console's legs sentence (its `LegOutcome::label()` carried the comma until this correction). The comma form in the template above and in section 6.4 is a presentation form that no code emits. `smt-contract/testdata/stop_leg_words.txt` lists the three words; it is read by the Rust test in `smt-contract/src/stop_legs.rs` and by `scripts/test_stop_leg_words.ps1`, which also requires the words in `webui-server.ps1` and `webui/index.html` and the absence of the comma form there.]

**Status, 2026-11-03 (step S6).** S6 wires the head PLC stop leg into the stop core, the homing stop and the door, under `plc-sim` and `plc-bench` only, as `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S6) records. `Invoke-Stop` calls `Invoke-HeadPlcStopFire` after `Set-StopHalts` and before `RAPIDSTOP` and the vendor boards, which is step 1 above. `Stop-HomingSearch` fires after `Set-StopHalts` and before its board frames. The door calls the leg's `Fire` before `$s.lock` is taken, through `$stopSync.headPlcStopType`, which its runspace resolves with `-as [type]`. Under plc the stop core makes no token request, because no gantry token exists before S10, and it calls no `Test-StopRequested`. Three departures from the text above, each labelled pending decision 16 in the code. (a) `Invoke-Stop` fires even when the homing stop or the door fired for the same stop, so one stop can send two STOP_REQ writes; the record keeps the latest outcome. (b) The PLC software-stop text's NOT SENT clause lists the gantry frames only, because the head leg has its own clause in the text; `frames_not_sent` in the journal still lists `STOP_REQ head PLC`. (c) The PLC's verdict reaches the record from the tick, through `Update-HeadPlcStopVerdict`, not by a wait in the stop core, so the head leg reads `SENT NOT CONFIRMED` until the tick sees the verdict. Under `plc-t13` and `plc-machine` no leg is fired: the head leg reads `NOT SENT`, labelled as not wired for that backend. The server sets no nudge port in S6, because there is no sidecar, so `Fire` sends no nudge; the nudge order of section 6.3 is not in force in the server until S7.

### 6.3 Timing and locks

- **`Fire(reason)`.**
  1. It sends one UDP datagram `STOPPED src=<door|main> fire=<n>` to the sidecar's nudge port, with
     `SIO_UDP_CONNRESET` off, non-blocking, errors counted and never thrown. This **mandatory** nudge goes first in both
     callers, so the nudge is sent before the stop is written, and the sidecar's generation moves when it reads the
     nudge (H15; the docstring of `plc_link.send_stop()`:
     "the stop generation moves first (commands issued earlier never write after it), then the door writes").
     - ⚠ **The honest limit.** "First" is **send order on two different sockets**: a loopback datagram to the sidecar,
       then a TCP write to the PLC. It is not receipt order. A queued write the link worker has already put on #1 when
       the nudge arrives can still reach the PLC before STOP_REQ does, or after it. If it arrives first, the PLC
       executes it. The stop then aborts a move that is still running (a finished move stays done, how many pulses
       follow is clone-dependent, and run-on is UNKNOWN until T8 and T15), but a VALVE_SET that turns a valve on stays
       on under the hold policy (the default, §6.6; `head-plc/INTERFACE.md` §5.1, HOLD = unchanged; only drop turns
       every valve off), and a SET_COUNT stays in effect, because an idle axis keeps COUNT_VALID through a stop. If it
       arrives after the latch, a move, a SET_COUNT or a valve-on is refused under STOP_LATCHED, while a valve-off or a
       DISARM is still accepted (`head-plc/INTERFACE.md` §4.5 and §4.6), so under hold an in-flight vacuum-off can
       still drop a held part after a stop. What the nudge guarantees is narrower: once the sidecar has read it,
       **no new** write is dispatched. plc_link has the same property in one process (`send_stop()` bumps `_stop_gen`
       under `_gen_lock`, and a send already past its check still completes), but here the window is wider than the
       microseconds H15 states, a departure from H15 that S0 records (§12.16). Not a safety function; residual 11.
  2. It takes `Monitor.TryEnter(_sendLock, 5)`, then makes one non-blocking `Socket.Send` of a pre-built Modbus TCP write
     (STOP_REQ D141 = 1, with the transaction id incremented), then releases the lock and signals the keeper.
  3. If **TryEnter is lost** (the keeper or the other caller is mid-Send), it sets the volatile `_pendingFire` flag and
     signals. The keeper sends the pending write within 5 ms, and Fire returns `COALESCED`, recorded as "sent by the
     keeper (coalesced)". A lost TryEnter is never NOT SENT, because one of the two writes is about to go.
  4. It returns `SENT`, `COALESCED` or `NOT_SENT` (#3 down, or a send error).
  - It never reads, never waits for a reply, and never takes `$s.lock` or any PowerShell lock.
- **The keeper thread** (`IsBackground = true`).
  - It holds `_sendLock` **only around its own `Send` calls**. Replies are read outside the lock and matched by MBAP
    transaction id, so a readback or a reconnect never holds the lock while it waits.
  - It sends a pending fire first. Its reply reads poll in slices of at most 2 ms and check `_pendingFire` between
    slices, so a coalesced fire waits at most one slice behind a readback. While it is reconnecting, #3 is down and
    Fire returns `NOT_SENT` itself, so no fire is left pending on a reconnect.
  - It owns the reply read and the readback (STATUS D100 + D141 + D114). It computes the verdict with an injectable
    clock (`Step(nowMs)` for tests), and resends once if needed (the second write of `stop_door_writes = 2`; the
    condition is pinned in step S5, and §2.1 records it as a deviation from H12).
  - It publishes the verdict through a volatile field and a `ManualResetEvent`.
  - **Liveness:** it reads D100 on #3 every 1 s. Three failed reads mark #3 down and start a reconnect. That catches a
    half-open connection, whose behaviour on the clone's idle timeout is unknown. Arm reads this link state (§2.8).
- **The server** updates `$script:lastStop.legs.head` in the tick (`Update-HeadPlcStopVerdict`). When the verdict is
  final, ~~or at 1 s,~~ it writes a `stop.legs` journal row and, if ACKNOWLEDGED, sends `STOPACK fire= epoch=` (§2.3). The
  `safe_state` row carries the legs **as known at that moment**.
  [Corrected in place 2026-11-05 (combined review, docs group, item r1-34): there is no 1 s fallback in the server.
  `Update-HeadPlcStopVerdict` returns nothing until the keeper has published its verdict for that fire (the stop's
  `head_seq`); until then the head leg stays `SENT NOT CONFIRMED` with "the verdict is pending", and no follow-up row is
  written.]
- **The door** ~~waits for the verdict for at most 300 ms in its own runspace, which does not block main. It then writes
  its 202 text.~~ [Corrected in place 2026-11-05 (combined review, docs group, item r1-34), to what step S6 shipped:
  **the 300 ms wait is not implemented.** The door fires the leg (`Fire('door')`, under `plc-sim` and `plc-bench` only),
  does not read the verdict, and answers at once. `Get-SentinelLegsText` writes the head part of the 202 text as
  `head PLC SENT NOT CONFIRMED (the STOP_REQ write left this PC; the verdict is pending)`, or the same with "is queued for
  the link; the verdict is pending" for a coalesced fire, or `head PLC NOT SENT (<why>)` when the write did not leave this
  PC; where the door fired nothing it reads `head PLC NOT SENT (the head PLC stop leg is not wired yet, so nothing was sent
  to it)`. The verdict reaches the stop's record from the tick (`Update-HeadPlcStopVerdict`) and is seen in
  `/api/status.stop_legs` and in the follow-up `stop.legs` row; the door's 202 never carries it.]
- **Parity.** `head-plc/host/gen_stop_leg_vectors.py` drives `plc_link._stop_readback` over a vector set and writes
  `stop_leg_vectors.txt` with the **sha256 of `plc_link.py`** in its header.
  - The C# test replays the vectors through `HeadPlcStopLeg.Verdict(...)`.
  - The parity covers the verdict rule. The number of writes differs from `send_stop()`, which writes twice (§2.1).
  - A stale hash fails the test with a message that names the regeneration command
    (`python3 -I head-plc/host/gen_stop_leg_vectors.py --write`). Because another team edits `plc_link.py`, the pin
    lands in S5, with that script, not in S1.
  - The C# source carries its own hash, pinned by `test_head_plc_stop_leg.ps1`. The namespace is versioned as
    `SmtHeadPlc.V1`, because Add-Type cannot redefine a type in one process.

**Status, 2026-11-03 (step S5).** The head PLC stop leg is written as C# 5 in `headplc.ps1` (`$script:HeadPlcStopLegSource`, a here-string beside the NIC watcher's), as `SmtHeadPlc.V1.HeadPlcStopLeg` with its `SmtHeadPlc.V1.Reading` type. Nothing calls it yet. `Fire(src)` sends the loopback nudge first, then makes one non-blocking send of the pre-built STOP_REQ frame under a 5 ms `TryEnter` of the send lock, and returns `SENT`, `COALESCED` or `NOT_SENT`. A coalesced write is sent by the keeper. The keeper's second write is pending decision 16, labelled as such in the code: it is sent only when no reply to the first write has come within 50 ms of the first sight of the write (`ResendNoReplyMs`), and only once. The 250 ms ack wait of section 2.5 is longer than the 150 ms window, so it cannot be the resend trigger. The readback window and gap, 150 ms and 20 ms, are `plc_link`'s `stop_confirm_window_s` and `stop_confirm_gap_s`, and the window starts at the first keeper pass that sees the write. The verdict rule is `plc_link._stop_readback`, implemented as `HeadPlcStopLeg.Verdict` and replayed over `head-plc/host/stop_leg_vectors.txt`, which `head-plc/host/gen_stop_leg_vectors.py` writes. The departures from this section's text are recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S5): the source is its own here-string, compiled apart from the NIC watcher; the window is measured from the keeper's first sight of the write; the send lock is also taken, by a timed try of 50 ms, to close a socket; and the keeper reads by non-blocking polls on each pass. The PLC legs of `New-StopLegs` and the stop core are S6. [Superseded in place by the step S6 status in section 6.2.]

### 6.4 Where the outcome is shown

| Place | Content |
|---|---|
| `/api/status.stop_legs` | the last stop's legs object, updated as verdicts arrive |
| `/api/stop` answer | the legs as known when it returns, plus `head.st` pending |
| door 202 text | a line appended to "STOP accepted by the second stop door…" (~:8875): `legs: head PLC SENT, NOT CONFIRMED (verdict pending); gantry board SENT NOT CONFIRMED; ZMC NOT SENT (the door cannot reach the ZMC; the server carries the stop out)` |
| journal | `safe_state.data.legs` and a final `stop.legs` row (new kind in EVENT_KINDS) |
| server console | one line: `STOP legs: ZMC ACK, gantry SENT-NC, head ACK (2/3)` |
| page | a stop banner with three rows in Persian: `پذیرفته شد` / `فرستاده شد، تأیید نشد` / `فرستاده نشد`, followed by "۲ از ۳ کنترلر توقف را تأیید کردند؛ برد گانتری هیچ تأییدی برنمی‌گرداند." and, word for word, "اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید." |
| Reset dialog | the last stop's legs and STOP_EPOCH (§4.3) |
| `launcher.session_end` | `stop_legs` of the last stop, read from `/api/status` before Stop-Ours |

[Corrected 2026-11-05 (combined review, item g1-32): read `SENT, NOT CONFIRMED` in the door-text row above as `SENT NOT CONFIRMED`; see the correction in section 6.2.]

**Status, 2026-11-03 (step S4).** The vendor path writes every row of this table. `/api/status.stop_legs` is the legs object of §6.1, with `unsent` on the head leg too: the design's head shape gives no list, and a NOT SENT head should say which frame did not leave. `verdict_ms` and `coalesced` are null on the vendor path, because a vendor verdict is final when the stop returns, so there is nothing to time. The `stop.legs` row is therefore written at once, after `safe_state`. It has severity `info`, so `v_stop` does not count it as a second stop (§8.4). The launcher reads `stop_legs` after the disarm and before Stop-Ours (step S4 entry).

### 6.5 Effect on beliefs

On any stop:

- ~~G is revoked (`gepoch++`) and `pendingZ` is cleared to DROPPED.~~ [Corrected in place 2026-11-05 (combined review,
  docs group, item r1-34), to what steps S6 and S10 shipped. **On the server**, under `plc-sim` and `plc-bench` (and a
  `refused` backend latched from one of them), `Revoke-GantryTokenOnStop` sets the token's `held` to false, counts the
  stop (`stops`) and sets the deny reason "a stop was carried out"; a grant that answers a request sent before the stop is
  an orphan and does not hold. **`gepoch` is the sidecar's:** when its stop generation moves (the nudge, the HL1
  `STOPPED` line, an observed STOP_EPOCH) `GantryArbiter.on_stop` revokes G, increments `gepoch`, empties the ledger and
  drops the axis snapshot. **The server has no `pendingZ` variable and clears no ticket at a stop.** `Test-GantryPendingZ`
  reads the tickets, so a Z ticket stays pending until the sidecar answers it (a command it had not written is answered
  `DROPPED why=stop`), the DONE rule ends it, or a fresh status shows an aborted axis idle (combined review fix g1 item 4
  of the headplc group). That is the safe direction: a pending Z move refuses the gantry token.]
- Aborted axes get `abort_span` and become unknown, which is believed down (§4.5).
- Under `plc`, the vacuum belief comes from the next VALVE_STATE readback, never from the policy alone.
- Under `vendor-udp`, beliefs are unchanged from today.

### 6.6 Vacuum on stop: hold or drop

| | Hold (**default**, the current behaviour) | Drop |
|---|---|---|
| Today's vendor | The stop sends 106r and the blow closes and **no vacuum-off**. Initialize-RunState re-believes held vacuums open (`cycle.ps1:3769-3775`). | not applicable (the vendor stop sends no vacuum-off) |
| PLC config | `ACTIVE_VALVE_POLICY = hold` in `write_config` | `= drop` |
| After a stop | Parts stay on the nozzles while air holds. The held list is kept. Reset honours `head_reset_keeps_held`. | All valves are off by PLC policy. The belief clears only when the VALVE_STATE readback shows 0. `Resolve-RunAfterHeadReset` runs per nozzle, and the run's held list is emptied. |
| Hazard | A held part over a board while the operator reaches in. Air loss drops it. | Parts fall where the head stands: onto the board or into the machine. |
| Who decides | hamed, as for drop (§12, decision 1) | hamed, under **G3** (target state defined by the owner, then outputs measured). |

- `plc.valve_policy_on_stop` selects the policy. [Written by step S14 as `Get-HeadPlcValvePolicy`, called by `Resolve-HeadBackendText`: see §1.1 and the step S14 status below.]
- Arm is refused (`valve_policy_mismatch`) if D118, read back **after ARM** (§4.2 step 9), shows anything other than the
  configured policy. A stop is fired first. [Step S14 writes the comparison as `Test-HeadPlcValvePolicyReadback`. Nothing calls it yet, because the arm sequence of §4.2 is not written, so no arm reads D118 back and no stop is fired by this check.]
- The UI shows "vacuum on stop: HOLD (PLC readback)". [Written in place by step S14b (`docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S14b)): a header badge and a line of the Reset dialog, built by one pure function from `/api/status.head_plc.valve_policy`. The variants are HOLD (PLC readback), DROP (PLC readback), the configured policy "configured, not read back", and a mismatch that names both. The badge is hidden under `vendor-udp`. Persian text pending the owner's native review.]
- [Superseded in place by step S11c, confirmed by step S14b, for the sentence "Nothing calls it yet, because the arm sequence of §4.2 is not written" in the bullet above: `Invoke-HeadPlcArm` calls `Test-HeadPlcValvePolicyReadback` at step 9, after ARM and after `ACTIVE_WDOG_MS` is read back, and fires the stop leg and refuses with `valve_policy_mismatch` on a not-ok answer. The pin written dormant by step S14 (`scripts/test_head_plc_reset.ps1` section D) has been live since S11c.]
- [Written in place by step S14b, for the Drop column of the table above ("After a stop"): `Test-HeadPlcValveDrop` is true only under `plc-sim` or `plc-bench` with the resolved policy `drop`. Under it `Get-HeadResetKeptNozzles` answers no nozzle, `Invoke-HeadInitPlc` keeps no nozzle open, the belief clears only when the VALVE_STATE readback reads 0 for every bit written, `Resolve-RunAfterHeadReset` then runs per nozzle, and the run's held list is emptied. A write that is not sent, not confirmed or not read back as clear leaves every belief as it was. Under `hold` and under `vendor-udp` nothing changes. A readback of 0 after a `hold` ARM is also what the ladder's default and an unwritten config give; this is a weak check for `hold`, recorded as a residual and not strengthened (step S14b).]

---

## 7. Heartbeat and watchdog

### 7.1 Beat conditions

The heartbeat thread writes HOST_HB (D140) every 100 ms (regmap GUESS) on #2, only while **all** of these hold:

1. **The lease is fresh.** A `LEASE` line arrived less than `lease_timeout_ms` (1500) ago, with `tid = main_tid` from
   HELLO.
   - The server sends leases **from the main thread only**: the tick's Update-HeadPlcLink, and Step-HeadPlcLink, which
     Test-StopRequested and every stop-serving wait call (§2.4). Each send checks
     `[Threading.Thread]::CurrentThread.ManagedThreadId` against the id recorded at startup.
   - A 30 s homing sweep, a park, the bottom-camera move, the pre-move raise and a route's ticket wait therefore keep
     the lease alive, because each of them serves the stop.
   - The door runspace and timers cannot keep the lease alive.
   - A main thread that is truly stuck (a hung dll call, a blocked send) sends no lease.
2. **The sidecar's self-check passes:**
   - #1 is up with `ST` fresh;
   - the contract is OK;
   - the link worker's loop age is under 500 ms;
   - the parent is alive;
   - HL1 to the server is not lost. [Written in place by the regression review fixes, group sidecar, 2026-11-06 (rank 2): the term is `hl1_lost` in `beat_conditions()`. It holds the beat from the moment the sidecar notes that HL1 is lost, and not from the end of the up to 0.5 s that `serve` then spends looking for the parent's death (§7.3). Before this the beat went on for that time, and fed the PLC's watchdog while the server had already begun its own stop.]
3. **The PLC is armed** (from `ST`), **or** the lease carries `resetwin=1`. The sidecar honours `resetwin=1` for at most
   60 s from its first appearance.
4. **No stop since the last successful ARM.** The lease's `stopgen` equals the `armgen` recorded at that ARM (§4.2
   step 8). **`resetwin=1` is exempt.** Before this fix the condition read "since the last Reset", which made the beat
   after any stop wait for a Reset that itself needed the beat.

When any condition fails, the heartbeat stops. HOST_HB_AGE (D116) grows, and at ACTIVE_WDOG_MS the PLC aborts with
STOP_CAUSE = WATCHDOG (4). This is **active starvation**: a host that stalls or dies stops the head by failing to beat,
without having to act, provided the PLC's watchdog works as `head-plc/INTERFACE.md` §5.2 says, which is unproven until
G6 (residual 11). A host that keeps renewing the lease while misbehaving is not caught this way.

**A departure from rule H3.** Rule H3 of `head-plc/INTERFACE.md` §4.8 asks for a link worker independent of the request
thread that adds 1 to HOST_HB every period and starts before any command, and its §5.2 says the heartbeat must come
from such a worker. This heartbeat thread runs in the sidecar, but it beats only while the conditions above hold: the
server's main thread has renewed its lease, the sidecar's self-check passes, and the PLC is armed with no stop since
that ARM or a Reset window is open. It therefore depends on the request thread on purpose, and nothing beats while the
server is disarmed and no Reset window is open. The reason (§0.1): a main thread that is truly stuck then stops the
beat and the PLC's watchdog is designed to abort, which an independent worker cannot do, so a hung PowerShell process
is designed not to keep the head armed. That is unproven until G6 (residual 11), and an executor that keeps running
while it leaves a nozzle down is still not caught. S0 records the departure in a note under H3 in `head-plc/INTERFACE.md` §4.8 and in the note in
`docs/HEAD-PLC.md` §4.4. H3 itself is unchanged.

**The watchdog runs in every state** (`head-plc/INTERFACE.md` §5.2). While the server is disarmed and no Reset window is
open, nothing beats, so the PLC sits WDOG_TRIPPED and STOP_LATCHED. That is the designed rest state: it holds nothing
armed, and only the arm sequence of §4.2 (window first, then CLEAR_FAULT) leaves it. Each disarmed period's watchdog
trip adds one stop event to STOP_EPOCH. STOP_REQ_COUNT does not move for it, because it counts only consumed STOP_REQ
writes (`head-plc/INTERFACE.md`, D114). A STOP_REQ fired by the disarm moves both, by one for each scan that consumes
it. The server attributes those events to the rest state, not to a self-stop (§2.8).

`test_head_plc_reset.ps1` runs the arm sequence against the mock with the watchdog live in every state. It asserts that
CLEAR_FAULT is accepted (not HOST_SILENT), that ARM is accepted, and that ACTIVE_* is read after ARM. The mutant that
sends CLEAR_FAULT before the window opens must fail.

### 7.2 Main-thread stalls

- Under `plc`, a stall longer than the lease timeout trips the watchdog **by design**.
- To set that number from evidence instead of a guess, step S1 adds **`server.main_gap`** under `vendor-udp` now
  (graft B).
  - **It measures the gap between lease points**, which are the places a lease would be sent: the tick, and every
    Test-StopRequested and Wait-AxesIdle iteration. A `Note-MainAlive` call at those points records the gap even under
    `vendor-udp`, where no lease is sent.
  - It is **not** the gap between ticks. That gap includes deliberate stop-serving waits of up to 30 s, and "lease = 3 ×
    p99.9" would come out at about 90 s.
  - It writes the largest gap, p50, p99 and p99.9 as a journal row once a minute.
  - It changes no behaviour.
  - It runs on the real machine on PS 5.1, with 15.6 ms timer granularity (noted near :2150).
- The lease and watchdog values in §12.4 come from those rows.
- **Status, 2026-11-03: step S1 wrote it.** `Note-MainAlive` and `Write-MainGapRow` are in `webui-server.ps1` and the
  `server.main_gap` kind is in `journal_store.py`. No row exists yet, because nothing has run on the machine PC.
  Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03, step S1).
- `test_head_plc_waits.ps1` runs a 30 s homing wait (Wait-IdleServingStop with the stand-in reporting not idle) against
  `mock_plc_serve` in `plc-sim`, with a 500 ms watchdog and a fake clock where possible. It asserts that STOP_CAUSE never
  becomes WATCHDOG and that the lease gap stays under 500 ms. A second case stops calling Test-StopRequested and must
  trip the watchdog.

### 7.3 Parent death and shutdown

- **Parent death.** The watch thread fires.
  - If the PLC is armed, it writes STOP_REQ = 1 **once on #2 (`hb`)**. This is an active stop, not a wait for the
    watchdog, and it is the only STOP_REQ the sidecar ever writes (its other writes that do not pass through
    QueuedWriter are the heartbeat on #2 and the config write, §2.4, and plc_link's `resolve_stale()` re-drive of a
    stale command, §2.3). It is a stop, so decision A's "the stop never enters the queue" applies.
  - ⚠ H12 says the stop uses **its own pre-opened connection**. #3 belongs to the server, which has just died. The
    sidecar still holds #1 and #2: #1 carries the link worker's poll and queued writes, and may be mid-transaction,
    while #2 is idle, because the beat stops once the parent is dead (§7.1, condition 2). So the write goes on #2. The
    watchdog, which starves within ACTIVE_WDOG_MS anyway, is the primary stop here (unproven until G6, residual 11),
    and this write is an extra. **This is a recorded deviation from H12**, amended docs-first in S0 (§12.16). [Written in place by step S8b, pending decision 16: the write is made only while the PLC is armed ~~(a fresh STATUS)~~ [Corrected in place by the regression review fixes, group sidecar, 2026-11-06 (rank 12): while the sidecar's cached armed flag is set, not on a STATUS read at that moment; see the correction at the end of this paragraph], once, through the hb transport, before the sockets close. See `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S8b).] [Written in place by the combined review fixes, group sidecar, 2026-11-05 (item 2): the write used to be skipped in the ordinary case. When the server dies, the HL1 connection closes with it, the sidecar saw HL1 loss first and exited 17 without asking whether the parent was gone, and the parent watch (polled every 0.5 s) never got to run. Now, when the HL1 link is lost (an end of file on the socket or an error), `serve` looks for the parent's death for up to 0.5 s (the parent process gone, or end of file on stdin), and when it finds it takes the path above: `STOP_REQ` once on #2 while ~~the PLC reads armed~~ [Corrected in place by the regression review fixes, group sidecar, 2026-11-06 (rank 12): the cached armed flag is set; see the correction at the end of this paragraph], then close and exit 10. With a live parent, HL1 loss still exits 17 and writes nothing. This makes the recommended option of decision 16, already implemented and labelled pending, reachable; **decision 16 is not decided**, and this adds one write of `STOP_REQ` in a case that had none. It is not a safety function: it is a write by a process that may itself be failing, through a network and a PLC scan, and the PLC's watchdog (unproven until G6) is the stop that does not depend on it.] [Corrected in place by the regression review fixes, group sidecar, 2026-11-06 (rank 12): "armed" in the two notes above means the sidecar's cached armed flag (`Sidecar.armed`), not a STATUS read at the moment of the exit. Only the link worker's passes set that flag, from the armed bit of the STATUS a pass has read (a busy pass only when that STATUS is under 0.3 s old), and a link going down clears it; `parent_death_stop` reads no STATUS and puts no age on the flag. So an ARM accepted on the command thread is not in the flag until the next pass, and an exit in that gap writes no STOP_REQ although the PLC is armed (the PLC's own watchdog is then the only stop), and a True left by an old pass can write one STOP_REQ more than was needed. Only the wording changed: when STOP_REQ is written has not changed, and decision 16 is not decided.] [Written in place by the regression review fixes, group sidecar, 2026-11-06 (rank 2): "With a live parent, HL1 loss still exits 17 and writes nothing" had a time in it that the text did not say. The exit comes after `PARENT_GRACE_S` (0.5 s) at most, and before this fix nothing was held for that time: a request admitted before the loss was still written to the mailbox, the heartbeat was still written, and a queued CFG, RESOLVE or ACKRESTART could still run. Now `serve` calls `_hl1_lost_hold` first. It refuses every request still queued (`RES st=REFUSED why=link_down`) and moves the stop generation (source `hl1_lost`), which revokes G on the sidecar, empties the Z ledger, drops the arbiter's snapshot and drops the CFG and verb jobs held for the old generation. `beat_conditions()` holds the beat (§7.1). The link's dispatch check refuses every operation except DISARM, NOP and STOP_ALL while HL1 is lost, under the link lock, so a request that the writer had already taken is not written either. Nothing is written to the PLC by any of this. The UDP nudge socket is not read during the grace: the queue is already emptied, the generation already moved and the beat already held, so a `STOPPED` nudge there would repeat what is done. This makes the stop path stricter after an HL1 loss with a live parent, and in no other case; it starts the PLC's watchdog window up to 0.5 s sooner. [Corrected 2026-11-06 by the re-review of fix chain 2, group sidecar (item 3): "and in no other case" is false, and "after an HL1 loss with a live parent" is not a condition. `serve` calls `_hl1_lost_hold` for every HL1 loss, before `_parent_gone_soon` has looked at the parent, so the hold, including the beat term `hl1_lost`, the refusal of the queue and the generation bump, applies whatever the parent is doing. With a live parent the beat stops up to 0.5 s sooner than the exit, as written above. With a parent that is gone the hold also runs, and the parent-death STOP_REQ of decision 16 now follows it: after `refuse_all` (whose done-callbacks run inline on the serve thread) and one generation bump, where before the hold it followed nothing; the observed order, and the time from the loss to the STOP_REQ on this code and on the code before the hold, are in the addendum of `docs/SAFETY-RESIDUALS.md` (2026-11-06, re-review of fix chain 2, sidecar). The hold's log line no longer says "with the parent alive": it says nothing about the parent, and the one line that names a live parent is written after the look. Item 2 of the same review corrects the sentence above that says the generation move "drops the CFG and verb jobs": that was true only after the main thread's bump. From the moment the sidecar notes the loss, which can be up to one `select` period (0.1 s) before the main thread gets to the hold, the sidecar itself refuses a CFG, RESOLVE or ACKRESTART job (`RES st=REFUSED`, `why=write_failed` for CFG and `why=link_down` for the verbs: words that exist), `write_config` writes nothing, and plc_link's `resolve_stale()` asks the same dispatch check of the stale command's own opcode before it re-drives it, so a stale DISARM, NOP or STOP_ALL is still re-driven and nothing else is.] It is not a safety function: the PLC's watchdog is unproven until G6, and the head leg of a software stop reaches no device today.]
  - Then it closes all sockets (linger 0) and exits.
- **Orphan.** No HELLO within 5 s of start, or no lease for 5 s while disarmed, means the sidecar exits.
- **Orderly shutdown** (the server's shutdown block :11938-11969):
  [Step S7b writes steps 1 and 2, BYE and the 1 s wait with the kill, under `plc-sim` and `plc-bench`. Step 3, the disposal of the stop leg's keeper, is not written and no step names it yet. See `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S7b), departure 7.]
  1. `BYE`. The sidecar stops the heartbeat, queues DISARM (a host write, so queued), flushes with a 500 ms bound, and
     exits. [Written in place by the combined review fixes, group sidecar, 2026-11-05 (completion-pass item 22): the 500 ms bound is a cap, not the whole budget. The BYE path has **one deadline, `BYE_BUDGET_S` = 0.8 s from the moment BYE is read**, shared by the wait for DISARM, the writer's flush and the joins of the worker threads; each takes what is left of it, and what has not finished at the deadline is abandoned (the threads are daemons) so that the process ends. Before this the waits were added one after another (0.5 s for DISARM, 0.5 s for the writer, the joins, and 2.0 s for the queued writer's stop), and the review measured 1.32 s with a stalled PLC link on loopback against the mock, past the server's kill at 1 s: the orderly DISARM then release became a kill, and the PLC fell back to its 500 ms watchdog. The server's 1 s (`HeadLinkByeMs`) is unchanged; the margin between 0.8 s and 1.0 s is for the interpreter's own exit, and the times measured are in the addendum of `docs/SAFETY-RESIDUALS.md` (2026-11-05, sidecar). It is a bound on what the sidecar waits for, not a guarantee that DISARM reaches the PLC: a transport that is stalled can still lose it, and then the watchdog is the stop.]
  2. The server waits up to 1 s for exit, then kills.
  3. It disposes the stop leg (#3).
  4. The existing runspace disposal and ZMC_Close follow.
- **The launcher.**
  - Stop-Ours (`Launch-SMT-Studio.ps1:357-378`) gains `elseif ($cl -like "*\head_link_service.py*") { $what =
    "head_link" }`. Its existing `*$root*` test also passes, because the server starts the sidecar by its absolute path
    (§2.2). This is a launcher change. `test_launcher_journal.ps1`'s Stop-Ours pin is extended with a command line in
    exactly the server's form.
  - Its close path is unchanged: door POST `/stop`, `/api/arm?on=0`, `launcher.session_end`, 500 ms, Stop-Ours.
  - A force-kill of the server is covered by parent death.

### 7.4 R7 (proposals, not decided)

**The conflict.** R7 says no retentive register is written cyclically until the bench shows which ranges are retentive.
HOST_HB is D140, inside D0..D199, which the manual says "supports retention" (ambiguous). A 10 Hz heartbeat is a
cyclic write. `head_v0` itself already breaks R7 (`docs/HEAD-PLC.md` §6.1, R7).

| Proposal | Effect | Cost |
|---|---|---|
| **P1** beat only while armed or in the Reset window | Already part of §7.1. Writes happen only during real use. | none |
| **P2** move HOST_HB to a range T17 shows volatile | Removes the conflict. | A layout change (new LAYOUT_ID) after T17. |
| **P3** a coil or M-bit heartbeat in a proven-volatile range | Same as P2. | Ladder and contract change. |
| **P4** gate field `r7_hb_ok` in HEAD-PLC-GATE.json, required for the `plc-bench` heartbeat | Makes the exposure an explicit, recorded decision. | none |
| **Session cap (graft A), `plc-bench` only** | After `plc.bench_session_cap_min` (default 30) the heartbeat stops, which disarms through starvation. A warning with the minutes left shows 5 min and 1 min before. It is **not applied** in `plc-sim` or `plc-machine`: in production it would trip the watchdog mid-pick. | The operator re-arms at the bench. |

The recommendation is in §12.2.

---

## 8. Status, faults and UI

### 8.1 Codes

**Refusal codes** (New-ActuatorRefusal(text, code), :6836):

| Group | Codes |
|---|---|
| Backend and link | `head_backend_refused`, `head_plc_link_down`, `head_plc_contract`, `head_plc_stop_leg_down`, `head_plc_reconnect_busy` |
| Arming | `head_plc_not_armed`, `head_plc_hb_not_reaching`, `head_plc_restart_unacknowledged`, `head_plc_unresolved_command` |
| Motion | `head_scale_unset`, `head_plc_window`, `head_plc_busy_after_abort`, `z_unknown_raise_cap`, `gantry_token`, `z_down_gantry_moving` (existing), `nozzle_not_declared` |
| Nozzles | `nozzle_not_on_plc`, `nozzle_r8_parked` |
| Outputs | `head_plc_no_blow`, `head_plc_no_purge`, `lamp_no_driver` |
| Z belief routes | `head_plc_z_zero_use_reset`, `head_plc_no_z_timing` |
| Config | `valve_policy_mismatch`, `head_plc_config_mismatch` |

**PLC refusal reasons from tickets** map as follows:

- `RES st=REFUSED why=<NAK>` becomes `head_plc_nak_<reason>`, for example `head_plc_nak_busy` or
  `head_plc_nak_count_invalid`.
- PULSE_ENGINE faults (FAULT_CODE 1) become `head_plc_pulse_engine`, with the axis named from AXIS_FAULT_MASK (D120).
  There is one code, not one per reason. The reason (1 RANGE, 2 READBACK, 3 START_TIMEOUT, 4 BUSY) is in the
  best-estimate build's private word D1100+a, which the contract does not carry (`head-plc/INTERFACE.md` §7.2), so the
  text tells the operator to read it in GX Works2.

**The cycle.**

- **`Resolve-RunRefusal`** (`cycle.ps1:2063`) gains a **code-first** mapping, placed before the text patterns at
  :2083-2087 and before the `head_needs_reset` branch at :2085. `$code` is already parsed at its top.
  - `head_plc_*` maps to the run fault codes `head_plc_link`, `head_plc_refused` and `head_plc_fault`.
  - `gantry_token` maps to `gantry_token`.
  - Under `plc`, the `head_needs_reset` branch yields `head_rebooted` for the BOOT_COUNT case only (§4.1).
- **Lists the new codes join**, each with its fixture:
  - Get-RunFaultCodes (:1161).
  - **RUN_FA** in `index.html` (`const RUN_FA` :9635): a Persian entry for every new run fault and plan code.
  - **Get-RunPlanCodes** (`cycle.ps1:47-49`). Its comment requires a RUN_FA entry and one fixture in
    `scripts/test_run_plan.ps1` for each code. The new plan codes are `nozzle_not_on_plc`, `nozzle_r8_parked` and
    `head_plc_no_blow`.
  - **Journal classifier.** `CLASSIFIER_VERSION` in `journal_store.py:171` goes from 18 to 19, with refusal-classifier
    rules for the new codes. The pin `js.CLASSIFIER_VERSION == 18` at `scripts/test_journal_store.py:1090` moves with
    it, with the reason written beside it, as for 11 to 18.
- **Blow under `plc`.** A plan whose rows have `blow_enabled` (the cycle adds `blow_on` ops at `cycle.ps1:1927`, :1948,
  :2010) is refused **before the run starts** by Test-RunPlanAgainst (`cycle.ps1:504`), with `head_plc_no_blow`. It
  reads cycle.json `blow.enabled` from `$facts.cycle`, which Get-RunPlanFacts (`cycle.ps1:449`, :480) already provides,
  together with a new `head_backend` fact from Get-RunPlanFacts. A run therefore never faults mid-place on its first
  blow.
- **Get-RunPlanHeadProblem** (`cycle.ps1:421`) is read by Get-RunPlanFacts (:466, filed as `head_unreachable` at
  :545) and by Get-RunPreflightProblem (:1589-1590). It checks the vendor head board's port and the tick's ping of it.
  Under `plc` it returns the head-PLC link problem that Get-HeadPlcProblem reads from the last ST, and sends nothing.
  That way a plan or preflight is not refused because the burned board does not answer.

**Status.** `/api/status.head_plc` carries:

- `link`, `contract`, `state`, `stop_cause`, `stop_epoch`, `boot_count`;
- `unresolved` (`seq` and `op` from the sidecar's `UNRESOLVED` line, §2.3, or null), `fault_code` and `fault_axes`
  (FAULT_CODE D106 and AXIS_FAULT_MASK D120, from ST), which the Reset dialog's lines and its `stale_ack` and
  `fault_seen` answers need (§4.3);
- `hb_age_ms`, `wdog_ms`, `valve_policy`, `lease_age_ms`, `resetwin`;
  [Written in place by step S14b (`docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S14b)): `valve_policy` is an object `{ configured, state, read, read_name, weak, why }`, built by `Get-HeadPlcValvePolicyStatus` from the resolved policy and the same check as step 9 of section 4.2. `configured` is `hold`, `drop` or empty; `state` is `readback` (fresh, ARMED, and equal to the configured code), `mismatch` (fresh, ARMED, and another number) or `unread` (anything else); `read` is the number read or -1; `read_name` is `hold` for 0 and `drop` for 1; `weak` is true for `hold` with `state` `readback`, because a 0 is also the ladder's default.]
- a `nozzles[]` array with `z_count`, `z_mm`, `count_valid`, `homed`, `pending`, `suspect`, `busy`, `done`, `aborted`,
  `fault`, `abort_span` and `parked`;
  [Written in place by step S11e: each element also carries `suspect_cause`, `known` and `unhomed`, and the block carries a `suspect` summary (the mask and the causes). The token, the stop legs and the lease age are not yet in the block.]
- `token` with `held`, `gepoch` and `pending_z`;
- `stop_legs`.

`ConvertTo-Json -Depth 5` (`Send-Json`'s default depth, :9690-9692, which `/api/status` calls at :9855) is enough,
because the structure is at most 4 deep.

### 8.2 8 versus 12: every place

`Get-HeadNozzleMax` returns 12 under vendor and 8 under `plc` (CAPS carries no axis count). The effective count is
`min($headCfg.nozzle_count, Get-HeadNozzleMax)`. `$headCfg.nozzle_count` already defaults to 8 (:2990) and is clamped to
1..12 (:3165-3176).

| # | Place | Under `plc` |
|---|---|---|
| 1 | `$nozzleLetters` 1..12 (:3196-3200) | unchanged (vendor letters). The PLC path uses axis indices. |
| 2 | cycle.json field validation `nozzle 1..12` (:3811, :3982), window_nozzle (:6120), the route at :11645 | schema bounds unchanged, because files are shared across backends |
| 3 | Plan check: Test-RunPlanAgainst's nozzle loop (`cycle.ps1:557-561`), fed by Get-RunPlanFacts (`cycle.ps1:449`). Under `plc`, two checks go before the `nozzle_not_fitted` check at :559-560: a nozzle above 8 gives `nozzle_not_on_plc`, and nozzle 5 or 7 gives `nozzle_r8_parked`. Get-RunPlanFacts' `nozzle_count` (:471) becomes the effective count, so a nozzle above the configured count stays `nozzle_not_fitted`, and the facts gain a `head_backend` fact. | refuses a plan naming a nozzle above 8 with `nozzle_not_on_plc`, nozzle 5 or 7 with `nozzle_r8_parked`, a nozzle above the configured count with `nozzle_not_fitted` (unchanged), or blow with `head_plc_no_blow` |
| 4 | 分组 batch clamp to 12 (`docs/udp-protocol.md` §10.23) | clamped to the effective count |
| 5 | Blow 1..12 (:7300, :7305, :7320, :7435) | refused or unreachable (§3.3) |
| 6 | Stop blow closes k 1..12 (:8564, :8805) | not applicable, recorded |
| 7 | `/api/machine` (:9860-9868): `head_controller = "${HeadIp}:2000"` and the flat `nozzles = 12` | **`nozzles` keeps its vendor value 12**, so nothing that reads it changes. A **new** field `head_backend = @{ kind; host; port; nozzles_effective; parked = @(5,7) }` is added. Under `plc`, `head_controller` reads `head PLC <ip>:<port>`. |
| 8 | `link_up` status text (:5465) `Head board (12-Z + 12-R + 24-Valves)` | under `plc`: `Head PLC (8-Z + 8-R + 8-Valves)`, with the PLC's ip and port and its link state from ST instead of "Unknown (UDP, unacknowledged)" |
| 9 | operator-console.html (:181, :223, :542, :606, :637; fallback board list :770-778) | reads `/api/machine.head_backend.nozzles_effective`. The fallback list says `head PLC <ip>`, nozzles 8, and purge and blow are disabled with Persian tooltips. |
| 10 | index.html nozzle grids | They do **not** read `/api/machine`. They are sized by `NOZZLE_COUNT` (`index.html:2691`), which the page takes from `/api/status.nozzle_count` (:10995-10998; row 11), so slots above the effective count are not shown. ~~Slots 5 and 7 are greyed with `nozzle_r8_parked`, from `/api/status.head_plc.nozzles[].parked` (§8.1).~~ [Corrected in place 2026-11-05 (combined review, docs group, item r1-63): **not written.** `renderNozzleCards` in `webui/index.html` has no parked handling, so under the head PLC cards 5 and 7 look like any other card (tag, Z height and buttons as for the others); the page uses the word "parked" only in the Reset dialog and in its refusal texts. What stops a person from moving them is the server's refusal `nozzle_r8_parked`. Greying the two cards from `/api/status.head_plc.nozzles[].parked` stays open. The first sentence of this row (slots above the effective count are not shown) depends on row 11, which is also not written.] |
| 11 | `$machineState.nozzle_count` (:5440), filled from `$headCfg.nozzle_count` and served as `/api/status.nozzle_count`; read by index.html's `NOZZLE_COUNT` (:10995-10998) and `vcalNozzleCount` (`index.html:4765`) | under `plc` it carries the effective count, so a config `nozzle_count` above 8 never shows nozzles 9 to 12 on the page |

**Status, 2026-11-03 (step S13).** [Written in place.] Rows 7, 8 and 9 are written. Row 7: `head_backend` is added to `/api/machine` and `head_controller` reads `head PLC <ip>:<port>` under a PLC backend; `nozzles_effective` under `vendor-udp` is `min(nozzle_count, 12)`. Row 8: the `link_up` head row is set after the table is built, so the vendor text is not edited. Row 9: the console reads `nozzles_effective` under a PLC backend only and keeps twelve under `vendor-udp` (departure 3 of the S13 entry), and its Z chips are capped too (departure 4). ~~Row 10 is S6's~~ [Corrected in place 2026-11-05 (combined review, docs group, item r1-63): row 10 is not S6's and is **not written** (S6 is the stop leg and wrote nothing of the page's nozzle cards): `renderNozzleCards` is unchanged, cards 5 and 7 are not greyed, and the refusal `nozzle_r8_parked` is what stops a move of them. It is an open item, listed beside item 6 of the S13 entry in the addendum to the entry "combined review fixes: docs" of `docs/SAFETY-RESIDUALS.md`.] and row 11 is not written: `$machineState.nozzle_count` is not changed, so a configured count above eight still shows nine to twelve on the page under `plc` (open item 6 of the S13 entry).

### 8.3 Persian messages and the 106r warnings

- **New REFUSAL_CODE_FA entries** (`index.html:3056`): every code in §8.1, using the §3.5 texts.
- **New REFUSAL_FA entry** (:3383), inserted **before** :3435. It is a **function** like the vendor's, not a fixed
  string, and it reads the legs from the message:

```js
[/^SOFTWARE STOP \(head PLC\): /, (msg) => 'توقف نرم‌افزاری (PLC هد): '
  + (/head PLC stop request ACKNOWLEDGED/.test(msg) ? 'PLC هد قفل توقف را بازخوانی کرد (این یعنی قفل گرفته شد، نه اینکه حرکت ایستاد)'
     : /head PLC stop request NOT SENT/.test(msg) ? 'درخواست توقف به PLC هد فرستاده نشد'
     : 'درخواست توقف به PLC هد فرستاده شد، ولی هنوز تأیید نشده')
  + '؛ فرمان‌های توقف برای برد گانتری فرستاده شد'
  + (/NOT SENT \(this PC could not send them\): ([^.]+)\./.test(msg) ? '، جز این‌ها که از این کامپیوتر بیرون نرفتند: ' + /NOT SENT \(this PC could not send them\): ([^.]+)\./.exec(msg)[1] + ' (کابل شبکه‌ای را که به همان برد می‌رود بررسی کنید)' : '')
  + (/then RAPIDSTOP\(2\)/.test(msg) ? '، و بعد برای ZMC.' : '؛ ZMC وصل نبود و چیزی به آن نرسید.')
  + ' هیچ بردی رسیدن فرمان را تأیید نمی‌کند و اثر 106r روی Z نازل‌ها ثابت نشده: اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید.']
```

  - The NOT SENT clause, the ZMC clause and the closing sentence are the vendor entry's own (:3435), **word for word**.
    The closing sentence keeps both the 106r warning and "اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید.".
- **A new entry** for `/^Head PLC command not queued/`. Under `plc`, the English refusals say "Head PLC command not
  queued: …", never "Head board command not delivered". The unanchored `/Head board command not delivered/` entry names
  192.168.2.116, so it is not shown for the PLC.
- **The three ZMC-loss texts that name the head board.** The Persian entries for `ZMC connection lost - machine
  disarmed` (:3432), `ZMC stopped answering - machine disarmed` (:3433) and `ZMC program restarted` (:3434) say the
  stop went "به برد هد" (to the head board). Under `plc` that is false: the head leg went to the head PLC. Each gains a
  `plc` variant, chosen by the page from `/api/status.head_backend`.
  - Each variant names "PLC هد" in place of "برد هد".
  - Each variant takes the head leg's verdict from the stop's legs object, in place of the blanket clause that none of
    them confirms receipt ("هیچ‌کدام رسیدن آن را تأیید نمی‌کنند"). The gantry board's leg still says it confirms nothing.
  - The ZMC clause and the E-stop sentence stay **word for word**. `test_head_plc_ui_strings.mjs` asserts that the
    E-stop sentence survives in every variant.
- **The 106r warnings** (the vendor Persian at :3435, and the `106r head` texts in Invoke-SoftwareStop and the door's
  202) stay word for word under `vendor-udp`. Under `plc`, the English warning sentence stays word for word too (§6.2).
  The per-leg strings go into:
  - `New-StopLegs`' `why` fields (English);
  - REFUSAL_CODE_FA under `stop_leg_head_plc_*` (Persian);
  - and the page's stop banner, which reads codes rather than matching text, and ends with the E-stop sentence.
- **`test_head_plc_ui_strings.mjs` asserts:**
  - every new code has a Persian entry;
  - `/^SOFTWARE STOP: /` does not match the PLC text;
  - the order holds;
  - the PLC entry's output contains `اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید.` and `اثر 106r` for all three head
    outcomes;
  - a NOT SENT gantry frame in the message appears in the output.

**Status, 2026-11-03 (step S6).** The REFUSAL_FA function entry for `SOFTWARE STOP (head PLC): ` is in `webui/index.html`, before the vendor's `SOFTWARE STOP: ` entry, and it is built from the legs as this section gives. Its closing sentence keeps the 106r warning and the E-stop sentence word for word. It reads `برد گانتری هیچ تأییدی برنمی‌گرداند` (the gantry board returns no acknowledgement) where the text above has `هیچ بردی رسیدن فرمان را تأیید نمی‌کند` (no board confirms receipt). The wording above would be false for an ACKNOWLEDGED leg, which is a read-back of the PLC's latch, so that is a departure, recorded in the S6 entry. `scripts/test_head_plc_ui_strings.mjs` checks the entry. The `stop_leg_head_plc_*` codes, the three ZMC-loss variants and the `/^Head PLC command not queued/` entry are not written in S6 and remain open.

**Status, 2026-11-03 (step S13).** [Written in place.] The three ZMC-loss variants are written as `REFUSAL_FA` entries before the vendor entries, each chosen by the page from `/api/status.head_backend`, each naming "PLC هد" in place of "برد هد", each taking the head leg's sentence from the stop's own text, and each ending with the vendor entry's E-stop sentence word for word. The `stop_leg_head_plc_*` entries and the `/^Head PLC command not queued/` entry are written. The plc form of `head_rebooted` is chosen from the English text, not from a new code (departure 8 of the S13 entry). Nothing on the server emits the `stop_leg_head_plc_*` codes (departure 5). `scripts/test_head_plc_ui_strings.mjs` checks all of it, with a mutant for each check that has one. The texts are pending the owner's native review, and the stop texts are page strings: a wrongly worded one can mislead an operator, and no stop function is edited.

[Written in place by the combined review fixes, group page (`docs/SAFETY-RESIDUALS.md`, 2026-11-05): **the run card's stop texts.** `PRD_WHY_FA` defined `head_plc_fault` twice (the S12 run-fault text and the S8b safe-state text), the later one replaced the earlier, and the E-Stop sentence of the earlier was lost (item r1-15). There is now one entry that names every cause of both (a fault, a pulse-engine fault, a watchdog trip, a restart while armed), and **every `head_plc_*` text of `PRD_WHY_FA`** (`head_plc_link`, `head_plc_refused`, `head_plc_fault`, `head_plc_link_lost`, `head_plc_watchdog`) ends with the vendor stop text's own sentence, word for word: "اگر چیزی هنوز حرکت می‌کند، E-Stop را بزنید." The sentence was added to four of them by that item; the owner may take the four out. `scripts/test_page_review.mjs` fails on a duplicate key in `PRD_WHY_FA`, `RUN_FA` or `REFUSAL_CODE_FA`, and on a `head_plc_*` text without the sentence. The texts are pending the owner's native review. A stop text stops nothing, and the head leg of a software stop reaches no device today.] [Written in place by the regression review fixes, group page (`docs/SAFETY-RESIDUALS.md`, 2026-11-06, rank 11): **the sentence above was not true of `head_rebooted`.** Under a PLC backend the server puts `head_rebooted` on a run as the BOOT_COUNT case (a restart of the PLC), `PRD_WHY_FA` has no entry for it, and the run card fell through to the vendor sentence of `REFUSAL_CODE_FA` (the head *board* restarted, press «⌂ ریست هد», no E-Stop sentence). There is now a second table, `PRD_WHY_PLC_FA`, with that one entry, which `prdWhyFa` reads first when the last status names `plc-sim` or `plc-bench` (`prdHeadBackendIsPlc`); it is made only of sentences the page already had (the restart refusal's two sentences, the "run stopped" and software-stop sentences of `head_plc_fault`, and the E-Stop sentence word for word), and under `vendor-udp`, `refused` or no status the vendor text shows as before. `scripts/test_page_review.mjs` now walks **every PLC-derived run-stop code**, read from `Get-RunFaultForRefusalCode`, `Get-RunFaultForResetCause`, `Get-RunFaultCodes` (`cycle.ps1`), `Get-HeadPlcStepCause` and `Step-HeadPlcLink` (`headplc.ps1`) and from `PRD_WHY_FA`, and fails for any that lacks the E-Stop sentence on the card under `plc-sim` and `plc-bench`. **One code is exempt by name, `gantry_token`**: its Persian line is the one recorded as awaiting the owner (rank 14 of the same review), so "every head-PLC run-stop cause carries the sentence" holds for every PLC-derived code except that one. [Corrected 2026-11-06 (`docs/SAFETY-RESIDUALS.md`, "re-review of fix chain 2: fixes, page", item 4): **that last clause is false.** The causes of the head-backend latch, `head_backend_t13_expired` and `head_backend_evidence` (`Invoke-HeadBackendLatch`, through `Enter-SafeState`, `Invoke-Stop` and `Stop-ActiveRun`), are PLC-derived run-stop codes too, and the run card shows the generic unknown-code line for both: no PLC named, no remedy, no E-Stop sentence. The walk the clause describes did not read the latch's callers. `scripts/test_page_review.mjs` now reads them and lists, on every run, the codes whose Persian text with the E-Stop sentence is awaited from the owner (`gantry_token`, `head_backend_t13_expired`, `head_backend_evidence`); no text and no behaviour of the page changed. The latch sets the backend to `refused` before the safe state is entered, and `prdWhyFa` reads `PRD_WHY_PLC_FA` for `plc-sim` and `plc-bench` only, so the owner's text for these two has to be readable under `refused` as well.] The new text is pending the owner's native review. Two more surfaces show the vendor `head_rebooted` text under a PLC backend and are not changed: the plan check's `RUN_FA.head_rebooted` and the vision-calibration page's `VCAL_CODE_FA.head_rebooted`.] [Also written in place by that group: the plan check's Persian for `nozzle_r8_parked` (`RUN_FA`) and the journal cause's title no longer say that decision 17 is unconfirmed or awaited (item r1-58): they say what section 3.5's row above says, parked until test T15-14 (rule R8), no Z or R move, no place in a plan.]

### 8.4 Journal rows

New EVENT_KINDS (`journal_store.py:304`):

- `head.backend`, `head.plc_link`, `head.plc_ticket` (DONE, REFUSED, EXPIRED and LOST only, so it does not flood);
- `head.plc_fault`, `head.token_denied`, `stop.legs`, `server.main_gap`, `head.reset_declared` (the tick: which
  nozzles, who, and `r8_parked`), `head.plc_restart_ack`.

New CAUSES (:419): `head_backend_evidence`, `head_backend_t13_expired`, `head_plc_link_lost`, `head_plc_watchdog`,
`head_plc_fault`.

The `safe_state` row gains `data.legs`. Journal depth 6 is sufficient. `CLASSIFIER_VERSION` goes to 19 (§8.1). [Superseded in place by the step S8b status in this section: 20.]

**Status, 2026-11-03 (step S3b).** `CLASSIFIER_VERSION` is 19 from step S3b, with the rule for `head_backend_refused` and the causes `head_backend_evidence` and `head_backend_t13_expired` (`docs/SAFETY-RESIDUALS.md`, step S3b). Step S12's own bump, which §10 gives as 19, becomes 20 when S12 adds its rules. The `head.backend` kind is not registered in S3b.

**Status, 2026-11-03 (step S4).** `stop.legs` is registered in step S4 with category `stop` and severity `info`, not `stop`. The `v_stop` view counts every row of severity `stop` except `stop.software` as a stop, and a `stop.legs` row describes a stop that `safe_state` already records. The other kinds of this section are still unregistered. `CLASSIFIER_VERSION` is unchanged by S4, because it adds no refusal rule.

**Status, 2026-11-03 (step S6).** The `stop.legs` row is also written by the tick. Under a PLC backend, when the head verdict of the latest stop is final, `Update-HeadPlcStopVerdict` moves the stop's head leg to it, and the tick writes one more `stop.legs` row and one console line with the legs as they now stand. That row has the same severity and category as the first, so `v_stop` still counts the stop once. `CLASSIFIER_VERSION` is unchanged by S6, because it adds no refusal rule.

**Status, 2026-11-03 (step S8b).** The causes `head_plc_link_lost`, `head_plc_watchdog` and `head_plc_fault` are registered as `safe_state` causes at severity `stop`, each with its rule for a row written without `data.cause`, and the kinds `head.plc_link` and `head.plc_fault` are registered (`warning`). `CLASSIFIER_VERSION` is 20, because the three causes add rules, a bump under section 8.1. The step S12 bump therefore becomes 21, not 20: the S12 row and the S3b status say 19 and 20, and they are superseded in place by this note. The titles are English until step S13, which owns the Persian strings. No row of the two kinds is written by the server in S8b.

**Status, 2026-11-03 (step S9b).** `head.plc_ticket` is registered in `EVENT_KINDS` at category `homing`, severity `notice`, with an English title until step S13. The design gives no severity; the entry records the choice as its departure 4. Its rule is the one above: DONE, REFUSED, EXPIRED and LOST. S9b writes only the LOST rows of the restart classification (section 2.3). The DONE, REFUSED and EXPIRED writer is not written, and no step names it yet. [Superseded in place by the step S9c status in section 10: the writers are written in S9c.] `CLASSIFIER_VERSION` stays at 20, because the kind adds no refusal rule and no cause. `docs/JOURNAL.md` documents the kind.

**Status, 2026-11-03 (step S9d).** The LOST row of a sidecar `RES st=LOST` (why `unconfirmed` or `exception`, outcome `lost: unknown`) is written as the other ticket rows are, through the link's queue and the tick. A `RES st=DONE` queues a DONE row on its state change, and the sweep's row is unchanged. A REFUSED or EXPIRED that moves a ticket from DONE queues one further row, labelled `refused_after_done` or `expired_after_done`: the single named exception to the one row per ticket, which this section did not state until now. A LOST or a DROPPED that follows a DONE moves the state and writes no row, and DROPPED is still not written. The restart's ticket is marked journaled, so the two paths cannot write one row twice. `CLASSIFIER_VERSION` stays 21. Entry: `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S9d). The owner's review decides which end wins for a REFUSED or EXPIRED after a DONE, and whether a LOST or a DROPPED after a DONE gets a row; neither is decided here.

**Status, 2026-11-03 (step S12), partial.** The classifier number that step S12 takes is **22**. Step S9b reserved it (this section, above), and S9d kept 21 until then. Step S12 adds three refusal causes with their rules, `nozzle_not_on_plc`, `nozzle_r8_parked` and `gantry_token` (`docs/SAFETY-RESIDUALS.md`, step S12), and `docs/JOURNAL.md` documents them. [Edit: the code adds four causes, the fourth being `gantry_board_zmc_owns_axes` for the step S10b init refusal, and it gives two rules that were missing (S11's arm text, and the STOP that arrived during a raise) to existing causes. See the step S12 addendum in `docs/SAFETY-RESIDUALS.md`.] The rest of the S12 row is written in the step's code commit, except its model-clock half, which is open: the fake sidecar, the count mirror, `wait_z` reading tickets under `plc`, and the cycle cases of `scripts/test_head_plc_cycle.ps1`. [Closed in place by step S12b: the model-clock half is written in the S12b code commit (the fake sidecar, the count mirror, `wait_z` reading tickets, the cycle cases). The classifier stays 22: step S12b adds no journal kind, no cause and no rule.]

**Status, 2026-11-04 (step S13).** The six head-PLC titles that said "(English until step S13)" are Persian (`journal_store.py`); a title is upserted at every start, so they change no rule. **`CLASSIFIER_VERSION` is 23.** The S13 entry of `docs/SAFETY-RESIDUALS.md` first said that it stayed at 22, and that was wrong for the step as a whole: the lamp refusal "Upper lamp has no driver ..." had no rule, so S13 adds the refusal cause `lamp_no_driver` (severity notice) with its rule, and it widens the `blow_policy` rule to take the two blow-route refusals of a PLC backend ("Head PLC: no blow-off valve is fitted"). A changed rule set is a bump (section 8.1). `docs/JOURNAL.md` documents the cause. The numbers are 19 (S3b), 20 (S8b), 21 (S9b), 22 (S12) and 23 (S13); the S12 bump is not rewritten. [The S13 entry's item 10 is marked in place, and its addendum says what was found.]

---

## 9. Tests

### 9.1 A mock you can serve

`head-plc/host/mock_plc_serve.py` is a **new** file, because the other team is editing `mock_plc.py`. It wraps
`mock_plc.serve(kind="mbap", host="127.0.0.1", port=0)`:

- It prints `MOCK READY port=<n>` and exits on stdin EOF.
- `--inject` options:
  - `drop_after=N`;
  - `delay_ms=N`;
  - `no_stop_latch` (STOP_REQ is accepted but never latches, for SENT NOT CONFIRMED);
  - `cleared_at_boot` (the boot latch is cleared, as CLEAR_FAULT clears it). A served mock boots latched, as
    `mock_plc.py` does, and the readback rule accepts a latch that was already set (`Satisfied`, `plc_link._stop_readback`:
    STOP_LATCHED, STOP_REQ 0, and the stop evidenced as consumed). The stop-leg tests start with this injection, so a
    `no_stop_latch` case cannot pass on a latch from boot (S5 fix, 2026-11-03). **Open for the combined review:** the rule
    still does not require a STOP_EPOCH advance. With the boot latch cleared, the no-latch case is the only check that
    separates the two; a firmware that latches nothing while already latched at boot would still read ACKNOWLEDGED.
    Whether to add the epoch condition to H12 and to both readbacks is a decision for the combined review, not made in S5.
  - `wrong_layout`;
  - `run_on_ms=N` (busy after an abort, for reason 4 and the assisted-raise bound; it sets
    `MockPlc(guess_decel_on_abort=True)`);
  - `max_connections=K`;
  - `cfg_fault=<drop_before_apply|drop_after_apply|tear:K>` (one shot: `MockPlc.add_fault(action, kind="write",
    addr=144, keep=K)`), for the failing config write of `test_head_plc_reset.ps1`.
- The watchdog stays live in every state, as in the contract.
- **Status, 2026-11-03: step S2 wrote `head-plc/host/mock_plc_serve.py` and `head-plc/host/test_head_mock_serve.py`.** Every
  injection above is implemented. Two meanings are chosen where this section leaves them open, and recorded in
  `docs/SAFETY-RESIDUALS.md` (2026-11-03, step S2): `drop_after=N` answers the first N requests on a connection and drops
  the next one before it is applied; `run_on_ms=N` fixes the hardware busy window at N ms, with the train's deceleration set
  so that the train stops at the end of that window. `mock_plc.py` is unchanged.
- Today `mock_plc.py`'s `__main__` only prints its docstring.

### 9.2 Vendor byte-identical (step S1, before any code change)

- `scripts/golden/vendor-udp-frames.txt` is captured with a recording Send-Head-Udp and Send-Gantry-Udp stand-in over
  these scenarios:
  - Reset;
  - homing with head init;
  - Z, R, valve, all-valves, blow, purge and lamp (upper and lower);
  - Invoke-Stop in both orders;
  - Stop-HomingSearch;
  - the door;
  - the software stop;
  - the cycle's 22-datagram golden (`docs/CYCLE.md:750`).
- `scripts/test_vendor_udp_golden.ps1` replays them and asserts **identical sequences**: board, payload and order, with
  times excluded.
  - In S1 it replays two ways: with no `$script:headBackend`, and with `'vendor-udp'`.
  - S3, which creates `headplc.ps1`, adds the third way: with `headplc.ps1` loaded.
- The 16 scripts with Send-Head-Udp stand-ins are **not edited**.
- test_cycle_pick's gap of 20 ms or less with order (:296-306) stays green.
- **Status, 2026-11-03: step S1 wrote `scripts/test_vendor_udp_golden.ps1` and `scripts/golden/README.md`.** The test
  replays the vendor frames over the server's own functions against recorders, in the two ways above. The golden file
  itself, `scripts/golden/vendor-udp-frames.txt`, is **not** committed by S1: it is bootstrapped from a CI log, as the
  README says, so the test prints one FAIL line until then. Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03, step S1).

**Status, 2026-11-03 (step S3).** The third replay mode (with `headplc.ps1` loaded) is not added yet. `scripts/test_vendor_udp_golden.ps1` keeps its two modes, and the golden file is still not committed. [Superseded in place by the combined review fix, report item r1-39 (2026-11-05): the replay with `headplc.ps1` loaded and the backend `vendor-udp` is now the third vendor replay, label `vendor-udp+headplc`, compared with the same golden; see the S3b status below and `scripts/golden/README.md`.]

**Status, 2026-11-03 (step S3b).** The third replay is written as the step brief states it: `headplc.ps1` is loaded at script scope, and `$script:headBackend` is set to `plc-sim` and then to `refused`. Under each, the server's own `Send-Head-Udp` guard runs (its text, taken from `webui-server.ps1` and renamed `Invoke-RealHeadSend`), no head frame may be recorded, and every head send must be refused. The replay with `headplc.ps1` loaded and the backend `vendor-udp` is not added in S3b. The golden file is still not committed. [Added later by the combined review fix, report item r1-39 (2026-11-05): that replay (`scripts/test_vendor_udp_golden.ps1`, label `vendor-udp+headplc`, backend variables read from `webui-server.ps1`'s own top-level defaults, cycle included, compared with the same golden, plus a check that no function of `headplc.ps1` shares a name with the server's or the test's own functions) exists now. The golden is bootstrapped from the tree of `9a657ae` with `-Reference`, not from the tip (`scripts/golden/README.md`).]

### 9.3 New PS tests (all `scripts/test_*.ps1`, discovered by run_ps_tests.ps1:82-83)

A row describes the test as it stands after S18. Each step adds the assertions for the code it lands, as §10 says.

| Test | What it proves |
|---|---|
| `test_head_backend_resolve.ps1` | modes; resolution at :27 runs before :718; Try-ConnectZmc refuses itself in `plc-sim` and `plc-bench` from all four callers (:718, :9287, :9421, :9530), and a static count fails on a fifth; refused subnets derived from `$ZmcIp`, `$GantryIp`, `$HeadIp`; the gate file is NO-GO with all gates open; the entry hash is **recomputed** from the SAFETY-RESIDUALS markers; t13 window bounds and the t13 address check; a clock driven past `t13_window.to` under plc-t13 enters the safe state and latches refused; evidence → safe state → latched refused; the NIC flag set by the C# handler (no scriptblock delegate); no auto-switch; headplc.ps1 missing → refused; `$script:zmcSimulated` is set by machine_sim only, never by `webui-server.ps1`; a gantry report is not evidence while `$script:zmcSimulated` is set, and is evidence otherwise; loopback addresses never count as a machine NIC [Step S14 adds section 11 of this file: the valve policy key (absent means hold; a value other than the strings hold and drop is refused; drop is refused unless gates.G3 is the string pass, in every PLC mode, under NO-GO and under a GO whose hash checks out), a pin of the policy codes against `head-plc/regmap.json`, and a mutant for each check. The committed gate file refuses drop.] |
| `test_head_backend_isolation.ps1` | `webui-server.ps1` loaded **alone** under EAP Stop: every edited function runs with headplc.ps1 absent. A static scan shows every new call in webui-server.ps1 and cycle.ps1 sits behind the inline backend test or `$null -ne ${function:X}` plus try/catch. test_safe_state_output's `$want` list still loads. |
| `test_head_plc_translate.ps1` | the site table (§3.3) row by row; the 7.2 window; InvariantCulture under `de-DE` and `fa-IR` thread cultures; scale unset; the count conversion of §4.1 with both signs and unequal scales; a Z ticket is DONE only with the DONE bit, ABORTED clear and DONE_SEQ reached, and records a height only with COUNT_VALID; **8 queued masked VALVE_SETs end with all 8 bits as commanded** against the mock; all-valves is one VALVE_SET; 8-vs-12; bits 4 and 6 masked out of every multi-axis command; the 22-golden → PLC op mapping table; the Send-Head-Udp guard returns `$false` under plc |
| `test_head_plc_link.ps1` | HL1 parsing (malformed lines dropped); the ticket state machine never reports a later state than received; a WOULDBLOCK on send is HL1 loss and never a wait; Step-HeadPlcLink sends the lease when due and drains without blocking; staleness by ST age after a drain; the bounded wait calls Test-StopRequested on every iteration; every stop-serving loop reaches Step-HeadPlcLink (static); Step-HeadPlcLink calls nothing in test_supervision's tick list, and test_supervision gains Step-HeadPlcLink in `$homingFns` and Update-HeadPlcLink in `$tickCallers`; a head-PLC stop inside Wait-IdleServingStop (both variants), Exit-HomeSensor or Invoke-GantryHome is worded with its cause, never "by the operator", and the vendor text is unchanged; supervision backoff with a fake sidecar; the Reconnect route refused while a run is active (running **or paused**) or armed, and absent from the `$readOnly` allowlist; a PLC self-stop while armed → `Enter-SafeState head_plc_watchdog/head_plc_fault`, found inside a wait |
| `test_head_plc_waits.ps1` | §7.2: a 30 s homing wait against `mock_plc_serve` with a 500 ms watchdog does not trip it; a wait that stops serving the stop does trip it [Narrowed in place by step S8b: stub-based, with a virtual clock, not against `mock_plc_serve`; see the S8b status in section 10.] |
| `test_head_plc_door.ps1` | modelled on `test_stop_sentinel.ps1`, with **real loopback receivers** under plc: the head receiver gets **0 datagrams**; the gantry receiver gets the feeders, 101n, 102n and 106r in order; the 202 count excludes head frames; the carry-out records `not_applicable`, never NOT SENT; `stop.software` files the entry under `frames_not_applicable`, in neither `frames_sent` nor `frames_not_sent`; Fire runs before `$s.lock`; the nudge datagram precedes the STOP_REQ bytes |
| `test_head_plc_stop_leg.ps1` | C# 5 compile; Fire non-blocking; TryEnter contention → COALESCED, and the keeper's next Send carries the pending write (order asserted; the 5 ms bound is checked in `test_head_plc_machine.ps1`); the keeper holds the lock only around Send; the 1 s D100 read marks a half-open #3 down; the keeper is a background thread; parity vectors with the hash header and the regeneration message; keeper verdict through `Step()`; against `mock_plc_serve --inject no_stop_latch` → SENT NOT CONFIRMED; the door path resolves the type with no Add-Type in the runspace |
| `test_stop_legs_vendor.ps1` | under vendor-udp: ZMC rc capture in Disable-Drives and Send-StopRapid; gantry never ACKNOWLEDGED; partial frames → NOT SENT with a list; journal `safe_state.data.legs`; `/api/status.stop_legs`; frames byte-identical (with §9.2) |
| `test_head_plc_stop_core.ps1` | under plc: Invoke-Stop makes **no** token request and calls no Test-StopRequested; the `safe_state` record still lists the relink commands; the software-stop text is built from the legs, shows NOT SENT as NOT SENT, keeps the warning sentence word for word, and keeps `head Z lifts and rotations` in `not_reached` |
| `test_head_plc_interlock.ps1` | §5.3: order assertions; the backstop pattern (and `CONNECT(` unmatched); static site coverage; each raw MOVE site checks `.refused`; Invoke-GantryHome and Exit-HomeSensor return `err` before any wait on a denial; Release-GantryTokenIfSettled lets the bottom-camera route lower its Z; `refused='gantry_token'` mapped before `zmc_move_refused`; the pending-Z strict belief blocks a feeder stroke from submit (**mutation:** remove the pending branch → the test fails); a pending VALVE-ON counts as ON and a VALVE-OFF stays ON until VALVE_STATE is 0 (**mutation** likewise) |
| `test_head_plc_reset.ps1` | Invoke-Arm → Invoke-HeadPlcArm order: window, HB age, epoch, resolve and acknowledge, CLEAR_FAULT, config, ARM, readback after ARM; a config write that fails (`--inject cfg_fault=drop_before_apply`, `cfg_fault=drop_after_apply` and `cfg_fault=tear:K` on the CFG write to D144) stops the sequence before ARM and sends no ARM, against the mock with the watchdog live in every state; Invoke-HeadPlcArm runs before the feeder and door halts are released and before `armed` is set, so a refusal leaves both halts set; a STOP served inside any of its waits ends it with nothing armed and nothing further queued; the ARM button with a latched FAULT refuses and sends no CLEAR_FAULT, while Reset with `fault_seen` matching clears it; a gantry-half failure leaves the PLC armed; a refused PLC arm from Reset answers "Reset stopped before anything moved" with the refusal's code, never "Reset armed the machine"; a non-default watchdog gives no false mismatch; a readback mismatch fires a stop; Invoke-Arm under plc prints "head live" only when the PLC is armed; the Reset route under plc reaches the sweep with the pinned order, and Invoke-HeadInitPlc sits after Invoke-HeadInit's rx check; the dialog's answers (`declared`, `r8_look`, `restart_ack`, `stale_ack`, `fault_seen`) are checked against ST at use, a stale `restart_ack` is not honoured, a `stale_ack` for a different SEQ is not honoured, the ARM button with an unresolved command refuses with `head_plc_unresolved_command` and sends no RESOLVE, the Reset route with the server armed, the gantry live and an unresolved command refuses with `head_plc_unresolved_command` before any write, and Disarm then Reset resolves the command, a Reset whose dialog showed the unconfirmed-command line without its confirmation carries no `stale_ack` and refuses with `head_plc_unresolved_command`, and a Reset with no answers is "nothing ticked"; auto-raise with bits 4 and 6 masked; an auto-raise whose DONE does not arrive within the bound lists the nozzle in `undeclared` and reports the timeout [combined review fix, report item g1-50, 2026-11-05: not in this file; written in `test_head_plc_init.ps1` section (G3) against the fake sidecar, with the assisted raise's wait bound, each with a mutant]; assisted raise off while the margin is null or `abs(max(S,T)) ≤ margin`, and on an aborted **up** move with `run_on_ms` the raise of `abs(max(S,T)) - margin` never commands the mock's carriage past 0 [combined review fix, report item g1-50: the `run_on_ms` half is NOT written, in any test file; the margin rule is tested by value in `test_head_plc_init.ps1` section (G)]; tick → SET_COUNT; unticked → `nozzle_not_declared` before any gantry MOVE; parked declarations; STOPACK → `resolve_stale` with `drop_after`; ACKRESTART only from the dialog; a sidecar restart reports the lost SEQ before CLEAR_FAULT; z-zero-here and z-timing refused; Get-NozzleWorkGate refuses while `z_pending` [Step S14 adds section D of this file for the valve policy: the resolved-policy accessor, the readback check (ok only on a fresh ST that is ARMED with `valve_policy` equal to the configured code, `valve_policy_mismatch` for every other case, including no status), a mutant for each check, and a pin that fails if `Invoke-HeadPlcArm` is written without calling the accessor and the readback. The arm-sequence cases of this row (the readback after ARM firing a stop, a non-default watchdog giving no false mismatch) wait for the sequence, which is not written.] |
| `test_head_plc_init.ps1` | **Written by step S11d.** `Invoke-HeadInitPlc` on the fake sidecar's init model (SET_COUNT, abort on a stop, the abort hold, COUNT_INVALID) and `machine_sim`'s model clock: the order of the steps and the place of the plc branch and of the stop before the first gantry MOVE (static); the auto-raise (one `MOVE_ABS 0` over the valid nozzles below 0, never axis 4 or 6, waited for); ticks and `SET_COUNT 0` (only a nozzle whose COUNT_VALID is clear); the parked pair by look; the answers parser; every refusal before a write; a stop served in each wait; the assisted raise and the abort hold; the valves; the status block; the Z limit source; the wait bound; the journal row; 15 static mutants, each killed. |
| `test_head_plc_reset_dialog.mjs` | **Written by step S11d.** The page's Reset dialog (`headPlcResetModel`, `headPlcResetQuery`, `headPlcResetBuild`, `headPlcResetDialog`, and their call in `pressResetRun`) in a node vm with a recording stub DOM: what a tick becomes on the request, that nothing is pre-ticked, that a cancelled dialog sends nothing, that vendor-udp asks what it asked before; 24 mutants of the page, each killed by a check. Not a browser. |
| `test_head_plc_cycle.ps1` | under machine_sim with the fake sidecar on the model clock: machine_sim's head model receives zero frames; a scripted Z left down during a gantry MOVE raises machine_sim's `drag` through the count mirror; the executor submits without waiting (its step time is measured but **not** asserted absolutely; order asserted); wait_z reads tickets; the gantry op uses Step-GantryTokenRequest and stays current on `pending`; Step-Run's call graph, leaving out Start-GantryMoveTo's `$raiseFirst`-guarded blocks, reaches no Test-StopRequested, Step-HeadPlcLink, Request-GantryToken or `Wait-*`, and no call of Start-GantryMoveTo inside that graph passes `$raiseFirst`; code-first Resolve-RunRefusal; a blow plan refused before start; vacuum VALVE_SET queued before the Z MOVE (FIFO order replaces the 20 ms gap)[Written in place by step S12b: the cases of this row are in `scripts/test_head_plc_cycle.ps1`, each with a mutant that it kills, and the fake sidecar is `scripts/sim/head_plc_sim.ps1`. Steps S12 and S12b together hold the whole row: code-first Resolve-RunRefusal and the blow plan are S12's checks (A) to (E), and the rest is S12b's. The world is brought up under vendor-udp and then switched to plc-sim, because the PLC arm sequence is not written; see `docs/SAFETY-RESIDUALS.md`, step S12b.] |
| `test_head_plc_ui_strings.mjs` | §8.3 |
| `test_head_plc_mutation.ps1` | §9.5 |
| `test_head_plc_machine.ps1` | **Windows, PS 5.1, real hardware only**: skipped when `$PSVersionTable.PSEdition -eq 'Core'` or there is no gate. Absolute bounds: Fire → socket send ≤ 10 ms; the keeper's coalesced write ≤ 5 ms; stop frames leave the PC within the T13 limit; the Windows parent watch. |

**Status, 2026-11-03 (step S3).** Written: the S3 extensions of `scripts/test_head_backend_resolve.ps1` (the modes, the T13 window, the refused /24s, the evidence rules, the NIC flag's handler, the `zmcSimulated` rule, the count of `Try-ConnectZmc` call sites, and the static token guard over `headplc.ps1`, `webui-server.ps1` and `cycle.ps1`), `scripts/test_head_plc_translate.ps1` (the Send-Head-Udp guard only) and `scripts/test_head_backend_isolation.ps1` (a static scan only). Not written: `test_head_plc_door.ps1`, the isolation test as this row states it, and the rest of the translate test. Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S3). [Superseded in place by the step S9 status in section 10: the rest of the translate test is written in S9, under `plc-sim` and `plc-bench`.]

**Status, 2026-11-03 (step S3b).** Written: `scripts/test_head_plc_door.ps1`, the part of its row that S3 can meet: under `plc-sim` and `refused` the head board gets no datagram, the gantry frames arrive in order, the frame count excludes the head frames, and the one head entry is not applicable, never sent; the static filing in `Invoke-SoftwareStop` is checked too. The Fire and nudge checks wait for S5 and S6. [Superseded in place by the step S6 status in section 9.3, which checks the door's Fire order statically and does not check the nudge.] The chip's static checks are in `scripts/test_head_backend_resolve.ps1`. Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S3b).

**Status, 2026-11-03 (step S4).** Written: `scripts/test_stop_legs_vendor.ps1`, the vendor part of its row. It covers the legs of a vendor stop, the captured return codes, the frames and their order (unchanged), the journal and status surfaces, the door's line, the page's wiring and the launcher's record, and it runs two mutations of `New-StopLegs` in a child scope, each of which a case must catch. The banner's words are checked by `scripts/test_stop_legs_page.mjs`. The PLC part of this row, `test_head_plc_stop_leg.ps1` and the door's Fire checks, belongs to S5 and S6. [Superseded in place by the step S6 status in section 9.3.] No PowerShell is installed where this was written, so the file was checked by reading only; CI (pwsh 7) and the machine's PowerShell 5.1 have not run it.

**Status, 2026-11-03 (step S5).** Written: `scripts/test_head_plc_stop_leg.ps1`, the part of its row that S5 can meet. It holds the C# 5 source checks and the pin of that source's SHA-256; the `Add-Type` compile; the parity vectors (the header hash of `plc_link.py`, the STOP_LATCHED bit, the window and gap, and each verdict and count); and, against `head-plc/host/mock_plc_serve.py` on 127.0.0.1 and against a loopback listener that never answers under a fake clock, the behaviours of section 6.3 that S5 owns. Not written here: the door's checks (Fire before `$s.lock`, the nudge before the STOP_REQ bytes through the door, and the door's use of the type with no Add-Type), which are S6's. [Superseded in place by the step S6 status in section 9.3.] The Python part is `head-plc/host/test_head_stop_leg_vectors.py`, run by `test_head_plc_python.ps1`. No PowerShell and no C# compiler were available where S5 was written, so the PowerShell test has not run in any environment.

**Status, 2026-11-03 (step S6).** Written in S6: the door's checks in `scripts/test_head_plc_door.ps1` (the textual order of `Fire` before the lock, the worker's type resolution with `-as [type]` and no `Add-Type`, the head fire recorded on the record, and the 202 legs line under a PLC backend); check (9) of `scripts/test_head_plc_stop_leg.ps1`, restated for S6; `scripts/test_head_plc_stop_core.ps1` (new), with the call graph under plc, the three fire outcomes in `New-StopLegs`, the PLC software-stop text, and the 2-of-3 case against `mock_plc_serve`; `scripts/test_head_plc_ui_strings.mjs` (new), for the REFUSAL_FA entry; and the list of headplc calls in `scripts/test_head_backend_isolation.ps1`, which grows from five to eight. The nudge's order before the STOP_REQ bytes is checked statically for the door only, because the nudge port is set by S7. [Superseded in place by the step S7 status below: the nudge port is set under `plc-sim` and `plc-bench`.] No PowerShell test was run in any environment.

**Status, 2026-11-03 (step S13).** [Written in place.] Written: `scripts/test_head_plc_ui_strings.mjs` extended (the row above names it and §8.3), `scripts/test_head_plc_console.mjs`, `scripts/test_head_plc_lamp.ps1`, `scripts/test_head_plc_machine_info.ps1` and `head-plc/host/test_head_camera_lamp.py` (in the directory the Python runner discovers, because `camera_service.py` needs `cv2`, which CI does not install, so the test runs the lamp functions' own source in a stub namespace). `$wantHits` of `scripts/test_head_backend_isolation.ps1` gains the two new calls from `webui-server.ps1`. The addendum to the S13 entry lists what ran and what did not.

**Python tests, run in the ps-tests job through `scripts/test_head_plc_python.ps1`.**

- The script runs `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py" -v`, because run_ps_tests.ps1
  discovers only `.ps1` and `.mjs`. [Edit 2026-11-05 (combined review fix r1-69): it now runs three discoveries, `-s head-plc/host`,
  `-s head-plc/tools` and `-s head-plc/ladder`, each with `-p "test_*.py"`, and applies every rule below to each folder. Before, the 306 tests of
  `head-plc/host` whose file does not start with `test_head_` (`test_mock_plc.py`, `test_plc_link.py`), the 130 of `head-plc/tools` and the 78 of
  `head-plc/ladder` ran in no job.]
- `python3 -I -m unittest head-plc/host/test_x.py` does **not** work: the path has a hyphen and `-I` drops the current
  directory (verified).
- The script fails when unittest exits non-zero, or when it reports 0 tests.
- **The files:**
  - `head-plc/host/test_head_link_service.py`: the sidecar against the mock. It covers the `sys.modules` import, queue
    states, contract mismatch (no D140 write before the contract check, `--inject wrong_layout`), the lease, the Reset
    window cap, parent death simulated with a dummy pid, the orphan exit, BUSY, the abort hold and R8 at dispatch, the
    non-blocking HL1 writer and ST coalescing (a reader that stops for 30 s), the nudge and STOP_EPOCH generation bumps,
    `HeadLink.send_stop()` with STOPACK, a nudge after a STOPACK does not consume it (`_bump_stop_generation()`),
    ACKRESTART, the restart lost-SEQ classification, a sidecar restart with a SEQ written but not consumed
    (in-process `MockPlc.freeze()` before the new sidecar opens) produces an `UNRESOLVED` line, and after `resume()`
    ACK_SEQ reaches the SEQ with no stop while the sidecar still reports it and refuses every send, and the session
    cap (bench only).
  - `head-plc/host/test_head_arb_model.py` (§5.3).
  - `head-plc/host/test_head_stop_leg_vectors.py`: the generator is reproducible and its hash is current.
- **Status, 2026-11-03: step S2 wrote `scripts/test_head_plc_python.ps1` and the first file it runs,
  `head-plc/host/test_head_mock_serve.py`.** The runner fails on a skipped test as well as on a failing one, and on a
  Python that cannot be found, because a test that does not run must not pass. It looks for `python3`, then `python`, then
  `C:\Python314\python.exe`, and uses the first one that runs (the other tests that call Python do the same). Recorded in
  `docs/SAFETY-RESIDUALS.md` (2026-11-03, step S2).

**Static guards, added to the existing token guard** (test_launcher_journal.ps1:118-132):

- `headplc.ps1`, `webui-server.ps1` and `cycle.ps1` are all scanned for `??`, `?.`, ternary, `&&`, `||`, `-AsHashtable`,
  `-Parallel` and `Join-String`. The two existing files pass today; scanning them whole catches new code in them.
- All three must start with a UTF-8 BOM (both existing files do) and use LF line endings.
- The C# source must avoid `$"`, `?.`, `=>` members, `nameof`, `out var` and auto-property initialisers (C# 5).

### 9.4 The isolation rule, which every step obeys

Every call from existing code into headplc.ps1 is written in one of two forms:

```powershell
if ([string]$script:headBackend -and [string]$script:headBackend -cne 'vendor-udp') { ... }
```

or

```powershell
if ($null -ne ${function:Invoke-HeadPlcStopFire}) { try { ... } catch { ... } }
```

Helpers the vendor path needs (`New-StopLegs`, the rc capture, the `refused` check in Invoke-GantryMoveCommand,
`Note-MainAlive`) live in `webui-server.ps1`. Tests never run the `webui-server.ps1` top level; they use
`scripts/lib/load_server.ps1`'s Open-ServerSource and Get-ServerFunctionText.

### 9.5 Mutation

- **Python:** the eleven arbiter mutants (§5.3).
- **PS** (`test_head_plc_mutation.ps1`): for each guard line in a list, it builds a mutated copy of the function text
  from Get-ServerFunctionText with that line removed.
  - **Each mutant must parse.** `[Parser]::ParseInput` must return zero errors. A mutant that does not parse is
    reported `invalid`, and the guard list entry is fixed (for example, by removing a whole `if` block).
  - It defines the copy in a child scope and runs the matching assertion from the interlock, translate, reset or stop
    core tests.
  - **A mutant is killed only by a Check failure.** An exception thrown while running it is reported `error`, not
    `killed`, and fails the harness.
  - It prints one line per mutant: `killed`, `survived`, `invalid` or `error`. Anything but `killed` fails.
- **The guard list:**
  - the backstop's `held` test;
  - Request-GantryToken at each route entry, and Step-GantryTokenRequest in the executor;
  - each raw MOVE site's `.refused` check;
  - the Z-down checks 3 to 9;
  - the `.refused` check in Invoke-GantryMoveCommand;
  - the Send-Head-Udp guard and the door's backend branch;
  - the unknown-raise cap;
  - the strict-belief branch, the pending-Z branch and the pending-valve branch;
  - Invoke-HeadPlcArm's window-before-CLEAR_FAULT order, its place before Invoke-Arm releases the halts, its stop-generation check after each wait, and the ARM button's refusal to clear a FAULT; [Written in place by step S11c: these four guard lines are in `scripts/test_head_plc_mutation.ps1`.]
  - the `na` filing line in Invoke-SoftwareStop;
  - Step-HeadPlcLink's call in Test-StopRequested.

### 9.6 pwsh 7 on ubuntu versus PS 5.1 on the machine

| Difference | Handling |
|---|---|
| Add-Type: Roslyn (C# latest) on 7, csc C# 5 on 5.1 | the static C# 5 guard (§9.3) |
| ConvertFrom-Json has no `-AsHashtable` on 5.1 | HL1 is not JSON. The gate and config files are read with ConvertFrom-Json into PSCustomObject and accessed by property only. |
| Files without a BOM read as ANSI on 5.1 | the BOM check, over all three files |
| `SIO_UDP_CONNRESET` throws off Windows | inside try (§2.3) |
| Event delegates from scriptblocks on thread-pool threads crash 5.1 | C# handlers only (§1.5) |
| ctypes Windows parent watch | the sidecar picks the implementation by `os.name`. Tests run the POSIX one. The Windows one is checked in `test_head_plc_machine.ps1`. |
| x86 process, 15.6 ms timer | absolute timing only in machine tests and T13 |

**Proposed for hamed (§12.10):** a `windows-latest` job running `powershell.exe -NoProfile -File scripts/run_ps_tests.ps1`
over a subset (headplc, stop leg, isolation, golden). `.github/workflows/ci.yml` says the machine runs PS 5.1 x86, and no
job runs it today.

---

## 10. Ordered small pushable steps

Each step is finished, tested and green on CI. `vendor-udp` stays the default and byte-identical throughout. **H** marks
a step that needs hamed.

| Step | Content | Needs |
|---|---|---|
| **S0** | **Docs first.**<br>1. The SAFETY-RESIDUALS entry (§11.3), with the `head-plc-gate:begin/end` markers placed but no GO.<br>2. This design as `docs/HEAD-BACKEND.md`.<br>3. **Amend `docs/HEAD-PLC.md` docs-first, recording each deviation and its reason:**<br>  - §4.6: no translator behind the name `Send-Head-Udp`, only a fail-closed guard plus typed branches; the door shares the server's #3 through `Fire()` instead of its own session.<br>  - §4.6: the ICMP gate becomes `Get-HeadPlcProblem`, `Invoke-HeadInit` gets the early branch `Invoke-HeadInitPlc` instead of synthesised reports (§4.2), a PLC restart arrives as the HL1 `RESTART` line, and the list of tests that must change is narrowed (the 16 stand-ins are not edited).<br>  - §4.7: three connections, main, hb and stop, with the door on stop.<br>  - §4.5: H12 and H15 as implemented, including the two deviations from H12, the **parent-death STOP_REQ on #2** and `Fire()`'s **single first write**, and the departure from H15, a window wider than the microseconds H15 states (§6.3).<br>  - §4.4: one note: the heartbeat is leased from the server's main thread, a departure from rule H3 (§7.1).<br>  - §10.5: host integration **may be written and tested offline and on the bench now**; nothing becomes usable on the machine before G5, G6 and the gate, except the stop-only `plc-t13` mode inside a committed T13 window (§1.4).<br>  - §4.8: its closing sentence ("Host integration is a later stage, after the bench results") is marked superseded, pointing to the §10.5 amendment.<br>  - §9.2: its host-integration bullet is marked superseded, pointing to the §10.5 amendment.<br>  - A header note, notes under G5 and G7 in §1.3, and a new §12 pointing to this design.<br>4. `docs/HEAD-PLC-GATE.json` (NO-GO) and its pin test.<br>5. §12's decisions 15 to 21 listed as open (`docs/HEAD-PLC.md` §9.3, item 10).<br>6. One-line notes in `head-plc/INTERFACE.md` §4.8: under H3 (the leased heartbeat, §7.1) and under H12 (the two deviations: the parent-death STOP_REQ on #2 and the single first write; and the H15 window, wider than the microseconds H15 states). | none |
| **S1** | Vendor golden capture (§9.2), replayed two ways, and its test. `server.main_gap` measured at **lease points** through `Note-MainAlive` (the tick, Test-StopRequested, Wait-AxesIdle) under vendor-udp. **No hash pin here.** | none |
| **S2** | `mock_plc_serve.py` with injections. `scripts/test_head_plc_python.ps1` using `unittest discover`. | none |
| **S3** | `headplc.ps1` skeleton. Backend resolution at :27. Try-ConnectZmc's own refusal, covering all four callers. The gate and modes, with the recomputed entry hash. The evidence latch, with the C# NIC flag, and the latch on the end of a T13 window (§1.4). `scripts/sim/machine_sim.ps1` gains the `$script:zmcSimulated` marker (§1.5). The header chip. The Send-Head-Udp guard, `$stopSync.headBackend`, the door preamble line, **Invoke-SentinelDoor's backend branch** with `Add-SentinelNotApplicable`, and the `na` filing in Invoke-SoftwareStop (`frames_not_applicable`). Every PLC site returns `head_backend_refused` (not wired yet). Arm refused under plc with "head PLC not wired". The isolation test. **The golden's third replay mode.** [Corrected by the combined review fix, report item r1-39 (2026-11-05): not delivered by S3, and S3b delivered only the replays under `plc-sim` and `refused`; the replay the row means, `headplc.ps1` loaded and the backend `vendor-udp`, compared with the same golden, was added by that fix.] The static guards over all three files. `test_head_plc_door.ps1`. `test_head_plc_translate.ps1`, created with its Send-Head-Udp guard assertion (the rest of its row lands in S9). `.gitignore` gains `/head-backend.json`, and `head-backend.example.json` is committed at the repo root. | none |
| **S4** | Vendor per-leg stop outcome: New-StopLegs, rc capture in Disable-Drives and Send-StopRapid, `/api/status.stop_legs`, journal, console, door line, page banner, Reset dialog, session_end. **This closes residual 8 in code for the vendor path (1 of 3).** | none |
| **S5** | The C# `SmtHeadPlc.V1.HeadPlcStopLeg`: Fire with nudge first, coalescing, the keeper holding the lock only around Send, the 1 s D100 read, a background thread. Parity vectors, **the `plc_link.py` hash pin with `gen_stop_leg_vectors.py --write` and a failure message naming it**, the keeper with `Step()`, tests against the mock. Not called from anything yet. | none |
| **S6** | Wire Fire into Invoke-Stop, Stop-HomingSearch and the door (before `$s.lock`), plus `$stopSync.headPlcStopType`. Legs reach 2 of 3 under `plc-sim`. The PLC software-stop text built from the legs, the REFUSAL_FA function entry, and the E-stop sentence test. Under plc, the stop core makes no token request. The arrangement this implements is §12.16, which stays hamed's decision; the code lands under `plc-sim` and `plc-bench` only. It extends `test_head_plc_door.ps1` (Fire before `$s.lock`, the nudge before the STOP_REQ bytes) and `test_head_plc_stop_leg.ps1` (the door resolves the type with no Add-Type). | none (decision §12.16 recorded before G7) |
| **S7** | Sidecar skeleton: HL1, the `sys.modules` import, the absolute-path start, stdout closed after READY, the log file, the HELLO token, the lease, the Reset window cap, the parent watch, the orphan exit, supervision, the Reconnect route (refused while a run is active or the machine is armed, not allowlisted), the Stop-Ours match (a launcher edit) and its pin, shutdown BYE, the non-blocking writer with ST coalescing, the nudge listener and the STOP_EPOCH generation bump. | none |
| **S8** | Link client: non-blocking submit on a non-blocking socket, tickets, **Step-HeadPlcLink in Test-StopRequested and Wait-AxesIdle**, test_supervision's two added names, the wait text that names a head-PLC cause, Update-HeadPlcLink in the tick, staleness by ST age, bounded route waits, Get-HeadBoardProblem → Get-HeadPlcProblem dispatch, contract check, link-down safe state, PLC self-stop safe state, `test_head_plc_waits.ps1`. | none |
| **S9** | Translator: ConvertTo-HeadPlcRequest, ConvertFrom-HeadFrame (verification only), site branches 1 to 12, scale and window, the count conversion, the ticket DONE rule, masked VALVE_SET and one-shot all-valves, pending Z and valve beliefs, 8-vs-12, R8 masking and parking, dispatch-time BUSY and the abort hold. | none |
| **S10** | Gantry token: Request-GantryToken for routes, Step-GantryTokenRequest for the executor, `REQ want=Z`. The Zmc-Exec backstop **without CONNECT**. 12 MOVE sites plus init with `.refused` checks. Release-GantryTokenIfSettled. Strict and pending beliefs. The Z-down gate, pending-Z, the model checker (state hashing, a time budget, the door in the alphabet) and the mutation tests. **H:** the bottom-camera centring allowance under plc (§12.5). | H (one sub-item) |
| **S11** | Arm, reset and datum: Invoke-HeadPlcArm first in Invoke-Arm, before the halts are released (window, HB age, epoch, STOPACK and RESOLVE, ACKRESTART, CLEAR_FAULT, config, ARM, readback), ending with nothing armed when a STOP is served inside it, refusing a FAULT or an unresolved command from the ARM button, keeping the PLC armed when only the gantry half fails, and the Reset route's `$script:armRefusal` check after Invoke-Arm; Invoke-HeadInitPlc after Invoke-HeadInit's rx check; the dialog's answers on the Reset request, checked against ST at use; Invoke-HeadInitPlc, the dialog (restart confirmation, unconfirmed command with its confirmation, auto-raise, tick, parked nozzles), the unticked stop, `head.reset_declared`, the auto-raise DONE bound, whose margin is set here and recorded in §2.5 (§4.2, step 2), the assisted raise (off until T8 sets the margin), the E-stop proxy keyed on the events, `head_needs_reset` narrowed, z-zero-here and z-timing refusals, Get-NozzleWorkGate. `CFG_Z_LIMIT_LO` from the in-memory `$headCfg.z_max_down_mm`, **with no loader change**. It adds Invoke-HeadPlcArm's four guard lines to `test_head_plc_mutation.ps1`. [Closed in place by step S12b, for one item of this row: `head_needs_reset` narrowed is written there. The rest of the row (the arm sequence, the dialog, the unticked stop, the E-stop proxy, the margin and the assisted raise) is not.] [Part written in place by step S11b: the sidecar verbs of this row (ARM, CLEAR_FAULT and SET_COUNT as REQ operations, RESOLVE, ACKRESTART, SUSPECT) and the server's pure builders and translator operations for them. `Invoke-HeadPlcArm` and everything else in the row stay open, in S11c and later.] [Part written in place by step S11c: `Invoke-HeadPlcArm` (steps 1 to 10 of section 4.2), the CFG line, the ARM button's and the Reset route's use of it, the Reset route's three answers (`restart_ack`, `stale_ack`, `fault_seen`) read from its query and checked against ST at use, the acknowledge path of `head_needs_reset`, and the four guard lines of `test_head_plc_mutation.ps1`. Open, in S11d and S11e: the Reset dialog on the page, `Invoke-HeadInitPlc`, the keep-open of the window for the Reset route, the declarations, the auto-raise and its DONE bound, the assisted raise, `head.reset_declared`, the unticked stop and the E-stop proxy.] [Part written in place by step S11d: `Invoke-HeadInitPlc` and its plc branch in `Invoke-HeadInit`, the keep-open of the window, the Reset dialog and its answers, the declarations (decision 15 tick with `SET_COUNT 0`, decision 17 look), the auto-raise with its DONE bound (margin 2000 ms, §2.5), the assisted raise (off until T8), `head.reset_declared`, the unticked stop `nozzle_not_declared` on the homing route and `/api/head/z-home`, and the `CFG_Z_LIMIT_LO` source. Open, in S11e: the E-stop proxy keyed on the events and the suspect state; the full status block of §8.1.] [Part written in place by step S11e: the suspect state of section 4.5, the E-stop proxy keyed on the events (`Note-HeadPlcEStopEvent`, ~~seven~~ six [corrected in the code commit of step S11e: six, two in `Test-GantryHealth` and four in `Sync-Hardware-State`; the count of seven was this entry's own miscount, and the code and its test say six] guarded calls in `Test-GantryHealth` and `Sync-Hardware-State`), the `SUSPECT` line and its read-back, `z_known` and `z_unhomed` with `suspect` in section 4.1, the gate (`Test-HeadPlcCountValid` with `unlessSuspect`, `Get-NozzleWorkGate`), the Reset's treatment of a suspect nozzle, `head.z_suspect` and the suspect fields of the status block. Still open: the rest of the status block of section 8.1 that is not about suspect, and persisting the mark across a server restart.] | **H** (§12.15 and §12.17 recorded before S11 merges; §12.15 recorded 2026-11-03, ~~§12.17 still to record~~ [recorded 2026-11-04: decided, option A]) |
| **S12** | Cycle: the fake sidecar on machine_sim's model clock with the count mirror into its lift model, tickets in z and wait_z, the non-blocking gantry token, code-first Resolve-RunRefusal, Test-RunPlanAgainst and Get-RunPlanFacts (8-vs-12, parked, blow), Get-RunPlanHeadProblem dispatched under plc, run fault codes, RUN_FA, Get-RunPlanCodes with fixtures, `CLASSIFIER_VERSION` 19 [superseded in place by step S8b: 21, see section 8.4]. [Superseded in place by step S9b: 22, not 21, see section 8.4. Step S12 is partial: its model-clock half is not written, see the status note for step S12 in section 10.] [Closed in place by step S12b: the model-clock half is written there. The fake sidecar is `scripts/sim/head_plc_sim.ps1` and the count mirror is `MachineSim.SetLift`; `wait_z` reads the nozzle's Z ticket under a PLC backend; the non-blocking gantry token in the executor was written by S10b and S12b adds its model-clock cases; the cycle cases are in `scripts/test_head_plc_cycle.ps1`. See the S12b status below.] | none |
| **S13** | Lamp (server, camera_service, page notice, test-leds.ps1), blow and purge refusals, /console caps, the `/api/machine.head_backend` field, the :5465 and :9863-9866 strings, the `plc` variants of the :3432, :3433 and :3434 Persian stop texts, all Persian strings and the mjs test. [Superseded in place by the step S10d status below: the Persian text of `gantry_board_zmc_owns_axes` is written there, pulled forward from this row, pending the owner's native review. The other strings stay here.] [Written in place by step S13 (`docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S13)): the entry first, then the code and tests. Its departures from this row and from sections 3.5, 3.6, 8.2 and 8.3 are listed in the entry, and the step S13 status in section 10 says what is and is not written. The Persian texts are pending the owner's native review.] | none |
| **S14** | Valve policy: `hold` wired with the post-ARM readback. `drop` is implemented behind config and refused until the gate records G3. [Partly written in place by step S14 (`docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S14)): the policy as a validated config value, the refusal of `drop` until `gates.G3` is the string `pass` (pending decision 12), the CFG word, and the check that step 9 of section 4.2 makes, as pure functions with tests. Not written: `Invoke-HeadPlcArm`, so `hold` is not wired to the arm sequence and no readback runs; see the step S14 status below.] [Written in place by step S11c: `Invoke-HeadPlcArm` calls `Test-HeadPlcValvePolicyReadback` after ARM, so `hold` is wired to the arm sequence with the readback. `drop` is still refused until `gates.G3` is `pass`.] [Finished in place by step S14b (`docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S14b)): under `drop` the valve step of `Invoke-HeadInitPlc` and `Get-HeadResetKeptNozzles` keep no nozzle; `/api/status.head_plc.valve_policy` and the page line "vacuum on stop: HOLD (PLC readback)" with its drop, unread and mismatch variants are written; the S11c call at step 9 and the S14 pin are confirmed live. `drop` is still refused until `gates.G3` is `pass`, so none of the drop branches can run on this machine.] | **H** (G3) |
| **S15** | Rust console: `smt-link/src/bin/console.rs` refuses `encode_soft_stop_all`'s head half when the backend file says plc, and says so. Optional: a `StopLegs` type in `smt-contract`. [Written in place by step S15 (`docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S15)): both parts. The refusal is in `smt-link/src/soft_stop.rs` and `smt-link/src/head_backend.rs` and is called from `console.rs`; the type is `smt-contract/src/stop_legs.rs`. See the step S15 status below for what is not done.] | none |
| **S16** | Bench enablement: hamed adds a `bench_sessions` entry and the PLC address. Decide R7 (P1, P4, the bench-only cap). | **H** |
| **S17** | The `t13_window` commit, then run T13. A T13 window puts the board on the machine PC's network beside the live ZMC and gantry board. `docs/HEAD-PLC.md` §7 connects nothing of the machine to the board until Part A (R1) is done and G1 to G3 have passed, and the single rule of `head-plc/bench/BENCH-FA.md` connects nothing of the machine, naming the machine computer and the machine network among it, until the gates (G0 to G8) have passed, with no exception; T13 cannot wait for all of them, because G6 needs T13. Rule R4 of `docs/HEAD-PLC.md` §6.1 (also R4 in `head-plc/bench/BENCH-FA.md` §3) puts bench work on a separate laptop, and §1.1 of `docs/HEAD-PLC.md` says to use a separate laptop, not the machine PC, while T13 runs the host stop path on the machine PC. Whether and how those rules admit the T13 link to the machine PC is hamed's reading and is open (§12.9); no T13 window is committed before he records it, and in any case not before Part A is done and G1 to G3 have passed. The mode checks neither. Neither hamed's reading nor Part A has a field in the gate file. G1 to G3 could be checked through the gate file's per-gate fields, but those are recorded as `pass` before the overall verdict only if hamed takes §12.12 (S14's drop already waits on such a record for G3). Whether `plc-t13` should then also require G1 to G3 recorded as `pass` is open under §12.9. | **H** |
| **S18** | The gate flip to GO, after G0 to G8, with the entry between the markers in SAFETY-RESIDUALS and its hash in the gate file. | **H** |

S0 to S15 need no hardware, and no decision except S10's sub-item, S11's two recorded decisions and S14's drop half.

**Status, 2026-11-03 (step S3).** S3 is partly done. What the entry `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S3) records as done is in the tree, and the rest of that entry's list of open items is not. The open items include the header chip and the `head_backend` status blocks, the golden's third replay mode, `test_head_plc_door.ps1`, the journal kind and its two causes, the PLC refusal at each site beyond `Submit-HeadPlcOp`, and the static isolation scan's full form. S4 has not started. [Superseded in place by the step S4 status below: S4 is done on the vendor path.]

**Status, 2026-11-03 (step S3b).** Closed by S3b: the header chip with plain labels and its `/api/status.head_backend` block; the golden's third replay (`plc-sim` and `refused`); [the vendor-udp replay with `headplc.ps1` loaded was not part of it and was added by the combined review fix r1-39, 2026-11-05;] `test_head_plc_door.ps1`, its S3 part; the three journal causes and `CLASSIFIER_VERSION` 19. Still open, with the step that owns each: the `head.backend` kind and its rows (no step yet), `/api/machine.head_backend` and the Persian labels (S13), the PLC refusal at each call site (S9), the Reset route's check on `$script:armRefusal` (S11), the runtime form of the isolation test (no step names it yet; the static scan remains), and the golden file (bootstrapped from a CI log). Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S3b). [Superseded in place by the step S9 status in section 10: the PLC refusal at each queued call site is written in S9. The other open items keep the owners named here.]

**Status, 2026-11-03 (step S4).** S4 is done on the vendor path, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S4). `New-StopLegs` returns the legs of a software stop from the stop core's record, and `Send-StopRapid` and `Disable-Drives` keep the ZMC's return codes for it. `/api/status.stop_legs`, `safe_state.data.legs`, a `stop.legs` row (severity `info`, see §8.4), the console line, the door's `legs:` line, the page banner, the Reset confirmation's last-stop line and the launcher's `stop_legs` are in. On `vendor-udp` the most a stop acknowledges is the ZMC leg, so 1 of 3, and no frame changes. The golden file is not committed, so the frame order is pinned by `scripts/test_stop_legs_vendor.ps1`, not by the golden. Under a PLC backend the head leg is `NOT SENT` until S5 and S6 wire it, a state labelled pending decision 16. [Superseded in place by the step S6 status: under `plc-sim` and `plc-bench` S6 wires it.] Residual 8 is closed in code for the vendor path only, and it is not closed physically (§6.1).

**Status, 2026-11-03 (step S5).** S5 adds the head PLC stop leg's code and its tests, as `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S5) records. Nothing calls the leg, so the head leg of every software stop is still `NOT SENT` under a PLC backend, and residual 8 is still open at the call level. [Superseded in place by the step S6 status below: the leg is called under `plc-sim` and `plc-bench`.] Step S6 is the next step. Its row says its decision §12.16 is recorded before G7, and S5 does not change that. [Superseded in place by the step S6 status below.]

**Status, 2026-11-03 (step S6).** S6 is written as its row states, under `plc-sim` and `plc-bench` only, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S6). Its 2-of-3 test is `scripts/test_head_plc_stop_core.ps1`. Still open, with the step that owns each: `plc-t13` is not fired (it must be before any T13 window, section 1.4); the nudge port and the HL1 `STOPPED` line (S7); STOPACK (S7 and S8); and `verdict_ms`, which is not measured. No PowerShell test has been run in any environment. [Superseded in place by the step S7 status below: the nudge port is set under `plc-sim` and `plc-bench`, and the HL1 `STOPPED` line is sent for a main-thread stop, not for a door stop; STOPACK stays with S8.]

**Status, 2026-11-03 (step S7), partial.** The Python side of S7 is written: `head_link_service.py` at the repo root, the sidecar skeleton, with `head-plc/host/test_head_link_service.py`. It has the HL1 line rules (strict parse, malformed lines dropped and counted), the HELLO token from stdin with `hmac.compare_digest` and the server pid check, the lease with its `tid` check, the Reset window cap (60 s from the first `resetwin=1` lease of a run, closed until a `resetwin=0` lease), the beat conditions (computed, never acted on: the step has no link, so every beat is refused with `no_link`, and `plc-t13` is never permitted), the orphan rules, the stop generation moved by the nudge, by HL1 `STOPPED` and by an observed STOP_EPOCH change, a non-blocking outbox with the ST slot coalesced, the parent watch (POSIX and the Windows ctypes branch, which is checked by reading only), stdin end of file, the exit codes, BYE, and the process behaviour: READY, stdout pointed at the null device after READY, the log file size-capped and rotated, the explicit path load of `plc_link.py` registered in `sys.modules` first, and the loopback-only bind. The 58 tests of that file pass under `python3 -I`, and the whole `head-plc/host` suite passes (110 tests), with none skipped. Each of six injected defects is caught by a test.

**Not done in S7, with the place each one belongs.** The row's server-side items are not in the tree, and this status is partial because of them:
- `headplc.ps1`: the sidecar's process functions (the command line, the READY parse, the start with its 5 s READY and 2 s connect, the HELLO and the token on stdin, the backoff 1, 2, 5 and 10 s, the five-restart budget in five minutes, the Reconnect function, the BYE and kill). `test_head_backend_isolation.ps1` (3) forbids any socket class name in `headplc.ps1`, so the TCP client belongs in `webui-server.ps1`, as section 2.1 has it.
- `webui-server.ps1`: the start after the stop leg, the nudge port passed to `HeadPlcStopLeg.SetNudgePort` after READY, the lease and the supervision run from the main loop under the backend test, `POST /api/head-plc/reconnect` (refused while a run is active or paused, or the machine is armed, and not on `$readOnly`), the BYE in the shutdown block, and the new calls added to the caller list of `test_head_backend_isolation.ps1` (2).
- The HL1 `STOPPED gen= epoch_seen=` line, sent after `Invoke-HeadPlcStopFire` on the main thread. The door's stop is not covered (section 6.3).
- `Launch-SMT-Studio.ps1`: `Stop-Ours` matches `\head_link_service.py` as `head_link`, with its pin in `scripts/test_launcher_journal.ps1`.
- `scripts/test_head_plc_link.ps1`, the S7 part of this file's row, by reading, for the PowerShell functions.
- Owned by step S8, as the row says: the connections #1 and #2, the lease sender in the tick and in `Step-HeadPlcLink`, `observe_stop_epoch` being called with each STOP_EPOCH read, the parent-death STOP_REQ on #2 (pending decision 16), and the listener that drops queued jobs on a generation bump.
- Owned by step S13: the Persian text of `head_plc_reconnect_busy`.

Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S7 addendum). No PowerShell test has been run in any environment for S7. [Superseded in place by the step S7b status below: S7 is complete.]

**Status, 2026-11-03 (step S7b).** S7 is complete, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S7b). The server side is written under `plc-sim` and `plc-bench` only: the sidecar's process functions in `headplc.ps1` (the command line in the server's quoting form, the READY parse, the start with its 5 s READY bound and its 2 s connect bound, the token on stdin after READY, the nudge port set on the leg after READY, the HELLO, a non-blocking HL1 send in which WOULDBLOCK is HL1 loss, the lease line, the backoff of 1, 2, 5 and 10 s with at most five restarts in five minutes and then `stopped`, the Reconnect refusal, and the BYE-and-kill stop); the TCP connect, the lease, the supervision and the Reconnect route in `webui-server.ps1`, with the route refused while a run is active or paused or the machine is armed; the shutdown BYE; the HL1 `STOPPED` line after `Invoke-HeadPlcStopFire`; and the launcher's `head_link` match with its pin. `scripts/test_head_plc_link.ps1` is written as the S7 part of its row. Still open, with the step that owns each: the link's #1 and #2 connections, the lease from the tick and from Step-HeadPlcLink, the parent-death STOP_REQ on #2, STOPACK and `observe_stop_epoch` (step S8, decision 16 for the parent-death write); the Persian text of `head_plc_reconnect_busy` (step S13); the stop leg's keeper disposal in the shutdown block (no step names it); the status or journal row of the supervisor (no step names it); and the start under `plc-t13` and `plc-machine` (step S17 and the gate). The door's stop sends no `STOPPED` line, as step S7 departure 4 has it; that stands. Residual 8 stays open, and nothing in this step models a stop accepted by two of the three controllers. [Superseded in place by the step S8 status below: the lease is sent by the tick and by Step-HeadPlcLink, not from the main loop; the sidecar's connections #1 and #2, the STOPACK and observe_stop_epoch calls, the parent-death STOP_REQ and the queued-job listener remain open after step S8, which does not write them.]

**Status, 2026-11-03 (step S8), partial.** S8 writes the server's side of the HL1 link under `plc-sim` and `plc-bench` only, as its row and sections 2.1, 2.3 to 2.6, 2.8, 6.3, 7.1 and 7.2 describe it: the line reader, the ticket table, the non-blocking submit `Submit-HeadPlcLine` (no caller until S9), the bounded drain, `Step-HeadPlcLink` with the lease, the causes `head_plc_link_lost`, `head_plc_watchdog` and `head_plc_fault`, and `Get-HeadPlcProblem`. It is wired into `Test-StopRequested`, `Wait-AxesIdle`, the tick's `Update-HeadPlcLink`, `Get-HeadBoardProblem` and the wait texts. The lease is now sent from the tick and from the stop-serving waits, not from `Invoke-HeadLinkPass`. Its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S8), with its addendum. Not written in S8: the sidecar's connections #1 and #2, STOPACK, the `observe_stop_epoch` calls, the parent-death STOP_REQ on #2 (pending decision 16), the queued-job listener, `scripts/test_head_plc_waits.ps1`, and the journal registration of the head-PLC causes. Under `vendor-udp` nothing this step writes is sent. [Superseded in place by the step S8b status below: S8 is complete.] [Superseded in place by the step S9 status in section 10: the REQ caller of `Submit-HeadPlcLine` is written in S9.]

**Status, 2026-11-03 (step S8b).** S8b finishes the S8 row and the list that the S8 status records as not written, as its entry `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S8b) states. Planned, in the code commit of the step: the sidecar's connection #1 `main` (the status poll, `ST` and `LINK`, the contract check of section 2.7, the reconnect backoff of section 2.6) and connection #2 `hb` (the beat of section 7.1, written only while `beat_conditions()` is empty), each through `HeadLink(PlcLink)`; the queued writer on #1 with `max_queue=32` and `max_age_s=5.0`, attached to the stop listeners; `CFG` handled as section 2.3 states, and `STOPACK` read as section 2.3 states, with `HeadLink.send_stop()` answering ACKNOWLEDGED once for it; `observe_stop_epoch` called with each STOP_EPOCH read; the three generation bumps in one counter whose listener mirrors the link's stop generation before the listeners drop the queue; the parent-death STOP_REQ on #2 while the PLC is armed (pending decision 16, its recommended option); BYE with DISARM queued; the server's `STOPACK fire= epoch=` once per ACKNOWLEDGED verdict; the lease cadence measured (section 7.2 and section 12 decision 4); `scripts/test_head_plc_waits.ps1`, stub-based; and the three causes and two kinds in the journal. Still not written in S8b, with the step that owns each: `REQ` (S9), `TOK` and `GRANT` (S10), `ARM` through `REQ` with `RESOLVE` and `ACKRESTART` (S11), the per-axis `done`, `aborted` and `cv` masks and the `z` and `r` counts in ST (S9), the restart's classification of a SEQ left unresolved (S9), and the Persian text of the head-PLC strings (S13). [Superseded in place by the step S9 status in section 10: REQ, the per-axis masks and the count fields of ST are written in S9. The restart classification is not, and no step names it yet.]

**Status, 2026-11-03 (step S9).** Planned, in the code commit of the step, as `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S9) records: the sidecar's `REQ` dispatch with the refusals of section 3.4 (`r8`, `busy`, `abort_hold`, `lease`, `unresolved`, and `token` for a Z-down move until S10), `DROPPED why=stop` from the queued writer, and the ST fields `done`, `aborted`, `cv` and the `z` and `r` counts; `headplc.ps1`'s translator (`ConvertTo-HeadPlcRequest`, `ConvertFrom-HeadFrame`, the count conversion of section 4.1, the window of section 3.2, the ticket DONE rule, the masked and all-valves `VALVE_SET`, the pending beliefs, the 8-vs-12 count and the R8 parking) with `Submit-HeadPlcOp` real under `plc-sim` and `plc-bench`; and the site branches 4, 5, 5a, 6 and 7 in `webui-server.ps1`. Not in this step, with the step that owns each: sites 1 and 3 and the arm sequence (S11), site 2 (open until S11), the lamp (S13), the token refusals other than Z-down (S10), and the restart classification of a SEQ left unresolved (no step names it yet, so it is open). [Superseded in place by the code commit of step S9, which is partial. Written: `REQ` with its refusals, the ST masks and count fields, the translator, and site branches 5, 5a and 7. Not written: site 4 (`Move-NozzleZ`) and site 6 (`Move-NozzleR`), which stay fail-closed under `plc-sim` and `plc-bench` behind `Send-Head-Udp`; and the restart classification, which is still open. The S9 entry in `docs/SAFETY-RESIDUALS.md` and its addendum record what the tests showed.] [Superseded in place by the step S9b status below: site branches 4 and 6 are written, the restart classification is written, and `plc.abort_hold_ms` is read. S9 is complete.] [Superseded in place by the step S10 status below: the Z-down `token` refusal that step S9 left in place is replaced by the gate of section 5.2 and by the sidecar's admission of a Z move at receipt.]

**Status, 2026-11-03 (step S9b).** S9b has no row in the table above. Its scope is the list that the S9 status and the S9 addendum record as not written, and its entry is (2026-11-03 (software, nothing fitted) - step S9b) in `docs/SAFETY-RESIDUALS.md`. Written in the code commit of the step, under `plc-sim` and `plc-bench` only: site 4 (`Move-NozzleZ`, through `Move-NozzleZPlc` and `New-HeadPlcZMoveOp`, with the height readback `Get-HeadPlcZSyncPlan` in the tick); site 6 (`Move-NozzleR`, through `Move-NozzleRPlc` and `New-HeadPlcRMoveOp`); the restart classification of section 2.3, with `Set-HeadPlcRestartLoss` and the `head.plc_ticket` kind; and `plc.abort_hold_ms`, read from `head-backend.json` with default 5000 and passed on the sidecar's command line. Not written, with the step that owns each: sites 1 and 3 and the arm sequence (S11), site 2 (S11), the token refusals other than Z-down (S10), the lamp (S13), and the ordinary `head.plc_ticket` rows of DONE, REFUSED and EXPIRED (no step yet). Decision 17 is implemented as its option A, labelled "pending decision 17", and is not decided. The R scale of site 6 is the vendor's 17.778 and is unmeasured (the S9b residuals in the entry). `CLASSIFIER_VERSION` is 21 from this step: the two PLC refusal texts of step S9 (the vacuum valves and the purge) take the rules `head_link` and `blow_policy`, which had no rule before (`docs/SAFETY-RESIDUALS.md` addendum, step S9b). The number this section reserved for step S12 is therefore 22, not 21. The ordinary `head.plc_ticket` rows of DONE, REFUSED and EXPIRED have no writer in the rows above; they are a continuation step, S9c, and are not part of S9b. [Superseded in place by the step S9c status below: S9c writes them.]

**Status, 2026-11-03 (step S9c).** S9c has no row in the table above, as S9b had none. Its scope is the ordinary `head.plc_ticket` rows that the S9b status records as not written, taken from the special brief of the step. Its entry is (2026-11-03 (software, nothing fitted) - step S9c) in `docs/SAFETY-RESIDUALS.md`. Written in the code commit of the step, under `plc-sim` and `plc-bench` only: the DONE row in `Update-HeadPlcDone`; the REFUSED rows, from the sidecar's `RES ... st=REFUSED` in `Set-HeadPlcLinkLine` and from a failed REQ write in `Submit-HeadPlcLine`; and the EXPIRED row, from the sidecar's `RES ... st=EXPIRED`. Each row is queued on the link (`journal`) where its ticket reaches its state, and the tick writes the queue through `Apply-HeadPlcTicketRows`, which `Update-HeadPlcLink` calls after the DONE sweep. ~~A ticket has at most one row.~~ [Edit: superseded in place by the S9d status below: one further labelled row is written for a REFUSED or EXPIRED that follows a DONE.] A refusal before any write (`no_link`, `bad_body`) has no row. `CLASSIFIER_VERSION` stays 21, because a `head.plc_ticket` row takes no cause. Not written, with the step that owns each: ~~the `RES ... st=LOST` rows outside the restart classification (no step names them, so they are open)~~ [Edit: written in step S9d, see the S9d status below], and the Persian titles and outcomes (S13). Decisions 16 and 17 are not decided. The residuals of the S9b entry stand, and the S9c entry adds the residuals of a DONE row, of a REFUSED row from a failed write, and of an EXPIRED row.

**Status, 2026-11-03 (step S9d).** S9d has no row in the table above, as S9b and S9c had none. Its scope is the three open items that the S9c addendum records, taken from the special brief of the step. Its entry is (2026-11-03 (software, nothing fitted) - step S9d) in `docs/SAFETY-RESIDUALS.md`. Written in the code commit of the step, under `plc-sim` and `plc-bench` only: a `RES st=DONE` queues its DONE row on the state change, a `RES st=LOST` queues its LOST row, and a `RES st=REFUSED` or `RES st=EXPIRED` that moves a ticket from DONE queues one further labelled row, not counted against the one-row rule, which is the single named exception (section 8.4). A LOST or a DROPPED after a DONE writes no row, and that is open for the owner's review, with which end wins for a REFUSED or EXPIRED after a DONE. Decisions 16 and 17 are not decided. The residuals of the S9c entry stand, and the S9d entry adds the residuals of a sidecar DONE, of a LOST row, and of the disagreement that a DONE row and a labelled row can record.

**Status, 2026-11-03 (step S10).** S10 has the row above, and the row is authoritative. Its scope is the gantry token (`TOK`, `GRANT`, `DENY`, `REL`, the backstop in `Zmc-Exec`, the 12 MOVE sites and the gantry-board init), the Z-down gate of section 5.2, the pending-Z and strict beliefs, the arbiter of section 5.3 with its model checker and mutants, and the interlock test. Its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S10), and the departures in that entry govern where this section is silent: `TOK` is judged on receipt, so the sidecar has no pending state; `LEASE` carries `fit` and `r8ok`; a stop revokes G on the sidecar; a Z leaves the ledger at DONE, at an end before its write, or at a stop; the S9 Z-down refusal is removed; I5 (no motion or valve dispatch under a stale lease) and I6 (no dispatch on a parked axis) are added to the model's invariants; and mutant M4 is killed in combination with M1 and M2, not alone (departure 9, an owner review item). Decision 5 is implemented as its recommended option, labelled "pending decision 5", and is not decided. [Corrected in place 2026-11-05 (combined review, docs group, item r1-78): no code carries the label "pending decision 5". Decision 5 is implemented as its recommended option by adding no allowance, so there is no line to label; the nearest thing in the code is a comment in `head_link_service.py` that says "labelled pending". Decision 5 stays open, and this is not a defect.] Not in S10: the Get-NozzleWorkGate refusals of section 4.7, which no step names for S10, and the arm, reset and cycle items of S11 to S13. [Code commit status, partial: the sidecar's arbiter, the TOK, REL, SUSPECT and LEASE rules, the model checker with its mutants, and the snapshot drop at a stop (departure 11) are written and tested. Not written: the server's token requests and backstop (section 5.1), the Z-down gate (section 5.2), the strict and pending beliefs (section 5.4), the checks at the MOVE sites, `Step-GantryTokenRequest` in `cycle.ps1`, and the PowerShell interlock and mutation tests. The server's S9 Z-down refusal is still in place, so no Z down reaches the sidecar. The addendum in `docs/SAFETY-RESIDUALS.md` states both lists.] [Superseded in place by the step S10b status below: the server side listed here as not written is written in step S10b.]

**Status, 2026-11-03 (step S10b).** S10b has no table row of its own, so the S10 row above is its scope, with the list of unwritten items in the S10 addendum (`docs/SAFETY-RESIDUALS.md`, step S10b). It writes the server side of the gantry token: `Step-GantryTokenRequest` in `cycle.ps1` before each gantry op (a Z move sends `REQ want=Z`, a gantry move sends `TOK want=G`), `Request-GantryToken` for the routes (300 ms, serving a stop), `Release-GantryTokenIfSettled` for the routes and `Update-GantryTokenRelease` in the tick, the `Zmc-Exec` backstop without `CONNECT(`, the `.refused` checks at the twelve raw MOVE sites ~~and the gantry-board init~~ [Edit: the gantry-board init has no `.refused` check, because it sends no ZMC command. It requests G and is refused while the ZMC is connected; see the departure in the S10b entry.], the Z-down gate of section 5.2 in `Move-NozzleZPlc` replacing the S9 refusal, the strict and pending beliefs of section 5.4, and `LEASE` with `fit=` and `r8ok=`. Departures, stated in the S10b entry and not in the design: the executor waits up to 1000 ms for G to be released before a Z down, and a grant answered for a `TOK` sent before the last stop is released by an orphan `REL` once the gantry is attested idle. Under plc no grant is made until the Reset declaration of step S11 exists, because `r8ok` carries decision 17 and nothing sets it yet. Decision 5 stays as S10 left it, with no allowance, labelled "pending decision 5". [Corrected in place 2026-11-05 (combined review, docs group, item r1-78): no code carries that label, see the correction in the S10 status above. Decision 5 stays open.] The owner-review items of S10 (departures 9, 11 and 12) are not changed. [Code commit status, step S10b: ~~written and tested as above~~ [Edit: the code was not committed when the S10c docs commit was made. It is committed as "step S10b: the server side of the gantry token", and its test results are in the S10c status below.] The HL1 `LEASE` line now carries `fit` and `r8ok`; the sidecar is unchanged.] [Results, step S10c, on the tree with `263b6c8`: the full suite passes 64 of 67 scripts. The three that fail are `test_vendor_udp_golden.ps1`, whose golden file is missing as before, and `test_page_board_reports.mjs` and `test_vcal_page.mjs`, which both need Persian text for `gantry_board_zmc_owns_axes`, a code the S10b code adds. The step is not complete until that text is decided. [Superseded in place by the step S10d status below: the text is written there, pulled forward from S13 under this blocker, pending the owner's native review.] See the results paragraph of the S10c entry in `docs/SAFETY-RESIDUALS.md`.] [Superseded in place by the step S10c status below: at the S10c docs commit the S10b code was not yet committed, and its full PowerShell run had not reached its summary.]

**Status, 2026-11-03 (step S10c).** S10c has no table row, and section 10 names no S10c step, so its scope is the workflow's: finish step S10b. The S10b code ~~is committed~~ [Edit: not true at this docs commit, which came before the code; the code is committed as the second commit of this step.] as "step S10b: the server side of the gantry token", with the two defects that its tests found named in that commit message and fixed before it. Two test-loader defects that the full PowerShell run exposed are fixed in the tests, not in the code: `scripts/test_cycle_data.ps1` and `scripts/test_board_send.ps1` now load `Test-GantryTokenMode`, which the S10b code calls from the step-15 section and from the gantry-board init route. [Edit: the loader defects were not only these two. `scripts/test_event_log.ps1` and `scripts/test_feeder_stop.ps1` needed the same name, and `scripts/test_cycle_sim.ps1` changed one expectation; the results paragraph of the S10c entry lists every change of this step.] No server behaviour changes in S10c, and `vendor-udp` is unchanged. Its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S10c). The run results are in the third commit of the step, which fills the S10b placeholder above. [Edit: the results commit is the fourth commit of this step, after `263b6c8` (the homing lines), not the third. See the commit order in the S10c entry of `docs/SAFETY-RESIDUALS.md`.]

**Status, 2026-11-03 (step S10d).** S10d has no row in the table above, as S9b to S9d, S10b and S10c had none. Its scope is the workflow's brief for the step, which takes the blocker that the S10c status and the S10c entry name: the Persian text of `gantry_board_zmc_owns_axes` in `REFUSAL_CODE_FA` and `VCAL_CODE_FA` of `webui/index.html`, pulled forward from step S13 and pending the owner's native review. Its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S10d). It changes no server behaviour and no refusal's code or English text; the change is the page's two tables. The step then runs the two page tests and the full PowerShell suite, and pushes the five local S10 commits with its own two. The check results are in the addendum of that entry, which is in the second commit of the step. Results: the full suite passes 66 of 67 scripts, and the one failure is `scripts/test_vendor_udp_golden.ps1`, whose golden file is missing as before. Decisions 5, 16 and 17 are not decided.

**Status, 2026-11-03 (step S11, partial).** The S11 row is not complete, and this step does not complete it. The row is the head PLC's arm, reset and datum layer, and it needs a sidecar vocabulary that section 2.3 does not fix, the E-stop proxy, the Reset dialog and decisions that are not taken. This step writes the part of the row that refuses and sends nothing: the Reset route's check on `$script:armRefusal` after Invoke-Arm, the ARM route's refusal with `head_plc_not_armed` naming the check, the clearing of `$script:armRefusal` before each route's Invoke-Arm call, `/api/head/z-zero-here` refused under plc (`head_plc_z_zero_use_reset`, decision 20 labelled pending, its recommended option), `/api/head/z-timing` refused under plc (`head_plc_no_z_timing`), and the plc checks of `Get-NozzleWorkGate` (`nozzle_moving` while a Z move is pending on the nozzle, `nozzle_unconfirmed` while COUNT_VALID is clear or no PLC status is held). Vendor-udp is unchanged: no frame, no order and no text on that path changes. Its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S11), and its test is `scripts/test_head_plc_reset.ps1`. Not written, and so open: `Invoke-HeadPlcArm` and the four guard lines of `test_head_plc_mutation.ps1`; the sidecar verbs RESOLVE, ACKRESTART, ARM, CLEAR_FAULT and SET_COUNT; `Invoke-HeadInitPlc`; the Reset dialog and its answers; the parked declaration (decision 17); `head_needs_reset` narrowed; the E-stop proxy keyed on events and the suspect state it needs; the margin of section 2.5 and the assisted raise; the unticked stop; `head.reset_declared`; and the Persian texts of the new codes (step S13). Decisions 16 and 17 are not decided. Decision 15 stays option A. Decision 20 is implemented as its recommended option and is not decided. Decision 17 must still be recorded before this row merges, as section 12.17 says. [Closed in place by step S12b, for one item: `head_needs_reset` narrowed is written in S12b. Every other item of the list above is still open.]

**Status, 2026-11-03 (step S12), partial.** S12 is partial, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S12). The code commit of this step writes the plan check under `plc` (`Get-HeadNozzleMax`, the head facts of `Get-RunPlanFacts`, the nozzle checks `nozzle_not_on_plc` and `nozzle_r8_parked` before `nozzle_not_fitted`, `head_plc_no_blow`, and `Get-RunPlanHeadProblem` reading the last status and sending nothing), the code-first mapping in `Resolve-RunRefusal` (`gantry_token`, `head_plc_link`, `head_plc_fault`, `head_plc_refused`), the three plan codes and the four run faults in their lists, their page words, their fixtures, and `CLASSIFIER_VERSION` 22 with three causes. It does not write the model-clock half, which stays open: the fake sidecar on machine_sim's model clock, the count mirror into its lift model, tickets in `z` and `wait_z`, the non-blocking token in the executor's call graph under `plc`, and the model-clock cycle cases of `scripts/test_head_plc_cycle.ps1`. It does not write the `head_needs_reset` narrowing of section 4.1 either (S11's open item 8). Decisions 16 and 17 are not decided, and decision 17's parked pair is labelled "pending decision 17" in the code. The entry records what its checks showed. [Closed in place by step S12b: the model-clock half (the fake sidecar, the count mirror, tickets in `wait_z`, the model-clock cycle cases) and the `head_needs_reset` narrowing are written by S12b. Decision 17 is decided (option A, 2026-11-04), so the "pending decision 17" label above is superseded. The non-blocking token in the executor's call graph was written by S10b; S12b adds its model-clock cases.]

**Status, 2026-11-04 (step S12b).** S12b writes the model-clock half of the S12 row and the `head_needs_reset` narrowing of section 4.1, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S12b). Written: the fake sidecar on machine_sim's model clock as a NEW FILE, `scripts/sim/head_plc_sim.ps1`, in-process, replacing `Send-HeadLinkLine` and `Read-HeadLinkLines` and handing its lines to the server's own parser (REQ walks SUBMITTED, QUEUED, WRITING and ACKED, and a move is DONE only through the ST fields; REFUSE, EXPIRE, LOST and silence can be injected; TOK is answered in the real arbiter's order; REL, LEASE and STOPPED are taken); the count mirror, one setter `MachineSim.SetLift` in machine_sim's C# class; `wait_z` under a PLC backend reading the nozzle's Z ticket through `Get-NozzleZWaitState` (a dispatcher in `webui-server.ps1`) and the pure `Get-HeadPlcZWaitState`, with REFUSED, EXPIRED, LOST and DROPPED going to `Resolve-RunRefusal`; `Update-HeadPlcNeedsReset` and the pure `Get-HeadPlcResetNeed`; the plc branch of `Get-HeadRebootedText`; the cause mapping in `Resolve-RunRefusal`, the preflight and the watch; and the cycle cases of `scripts/test_head_plc_cycle.ps1`, each with a mutant. The two new headplc calls from `webui-server.ps1` are added to the isolation test's `$wantHits`. Not written, and so open: the BOOT_COUNT acknowledge path (the Reset dialog and ACKRESTART, S11 item 6); the assisted raise and its margin (S11 item 10); the Persian texts of the plc latched case and of the `head_plc_ticket_*` causes (S13); a time bound for `wait_z` under plc [Closed in place by the combined review fixes (f65e237, r1-10); bracket added 2026-11-06 (regression review fixes: docs, rank 44): `Get-HeadPlcZWaitState` ends `wait_z` as `head_plc_ticket_lost` when a Z ticket is still SUBMITTED, QUEUED, WRITING or ACKED `HeadPlcZWaitMaxMs` (120000 ms) after it was born. The figure is chosen, not measured. The ticket stays open and its gates stay shut: the bound ends the host's wait, tells the PLC nothing and releases nothing.]; the head PLC arm sequence, which is why the harness brings the world up under vendor-udp and then switches. `vendor-udp` is unchanged in frames, order and text. Decision 17 is decided (option A), decision 16 is not decided, decision 15 stays option A. `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-03 (step S13).** S13 writes the whole row above, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S13). Written: the lamp refusal in `Set-Lamp`, in `camera_service.py` and in `test-leds.ps1`, and the page's notice; the blow-route refusals with a code; the `/console` caps; the `head_backend` field of `/api/machine`; the `link_up` head row; the Persian texts of every code the server emits under the head PLC; the three stop-text variants; and the journal's six Persian titles. The vendor path is unchanged in frames, order and text, and no stop-path function is edited. Not written, and so open (the entry lists each): the owner's native review of the Persian; the `106r head` record under `plc` (S13 does not touch the stop core), and so the emitter of `head_plc_stop_no_blow_close`; `$machineState.nozzle_count` (row 11); the Reconnect button of section 2.6; the `head_plc_nak_*` and `head_plc_pulse_engine` codes' Persian. Decision 17 is decided (option A), decision 16 and decision 14 are not decided, decision 15 stays option A. `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-03 (step S14), partial.** S14 is partial, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S14). Its row says that `hold` is wired with the post-ARM readback and that `drop` is refused until the gate records G3. The arm sequence that the readback belongs to, `Invoke-HeadPlcArm`, is not written (the S11 status above lists it as open), and neither are the sidecar verbs it needs, so the first half of the row cannot be completed. What S14 writes is the part that does not need the sequence, in `headplc.ps1`: `Get-HeadPlcValvePolicy` (the key `plc.valve_policy_on_stop`, absent means `hold`, any value other than the strings `hold` and `drop` is refused, and `drop` is refused unless `gates.G3` is the exact string `pass`, pending decision 12), its call in `Resolve-HeadBackendText` (a PLC backend with an invalid policy resolves to `refused` with the reason; `vendor-udp` never reads the key), `Get-HeadPlcResolvedValvePolicy` (the name and the CFG word, pinned against `head-plc/regmap.json`) and `Test-HeadPlcValvePolicyReadback` (fresh ST, state ARMED, `valve_policy` equal to the configured code; every other case answers `valve_policy_mismatch`). Tests: `scripts/test_head_backend_resolve.ps1` section 11 and `scripts/test_head_plc_reset.ps1` section D, each check with a mutant, and a pin that fails if `Invoke-HeadPlcArm` is written without calling the two functions. Not written, and so open: `Invoke-HeadPlcArm` and the CFG line (S11); the valve step of `Invoke-HeadInitPlc` and the rule that `Get-HeadResetKeptNozzles` keeps nothing under drop (section 6.6's table); the `valve_policy` field of `/api/status.head_plc` and the page line "vacuum on stop: HOLD (PLC readback)". A configured policy takes effect only after an ARM latches it, and for hold a readback of 0 is also the boot default, so that check is the weaker of the two. Decision 1 and decision 12 are not decided, decision 16 is not decided, decisions 15 and 17 are decided (option A each). `vendor-udp` is unchanged, no stop-path function is edited, `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO. [Superseded in place by step S11c, for "`Invoke-HeadPlcArm` is not written" and "no readback runs", and by step S14b, for the three items after "Not written, and so open": the arm sequence exists and calls the readback; the valve step under drop, the rule that `Get-HeadResetKeptNozzles` keeps nothing under drop, the `valve_policy` field and the page line are written. See the S14b status below. The sentence about the weaker check for hold stands.]

**Status, 2026-11-04 (step S11b).** S11b is S11 part 1, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S11b). Written: the sidecar's REQ operations ARM, CLEAR_FAULT and SET_COUNT with their dispatch refusals, the verbs RESOLVE, ACKRESTART and SUSPECT (section 2.3, the S11b status), the clearing of a lost SEQ as decision 22 option A (labelled "pending decision 22" in the code), `ConvertTo-HeadPlcRequest` for the three operations, three pure verb-line builders and `Submit-HeadPlcVerb` in `headplc.ps1`, the `cmd` and `verb` ticket kinds, and the reading of the new `UNRESOLVED` words. Not written, with the step that owns each: `Invoke-HeadPlcArm`, its STOP-served exit, the CFG line builder and the four guard lines of `test_head_plc_mutation.ps1` (S11c); the Reset dialog and its answers, `Invoke-HeadInitPlc` (S11d); the unticked stop, `head.reset_declared`, the parked declaration, the margin of section 2.5 and the assisted raise (S11e and later). Nothing on the server calls the new sender, so the machine still cannot be armed under the head PLC. Decision 22 is created by this step and is not decided. Decision 17 is decided (option A), decision 16 is not decided, decision 15 stays option A. `vendor-udp` is unchanged, no stop-path function is edited, `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-04 (step S11c).** S11c is S11 part 2, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S11c). Written: `Invoke-HeadPlcArm` (section 4.2, steps 1 to 10) with its stop-served exit, the CFG line builder, the LEASE line's `resetwin` and `armgen` words, the sidecar's ST word `awdog`, `Invoke-Arm`'s call of the sequence first in its body with a refusal that releases nothing, the ARM route's answer with the refusal's own code, the Reset route's reading of `restart_ack`, `stale_ack` and `fault_seen`, the BOOT_COUNT acknowledge path, and the four guard lines of `test_head_plc_mutation.ps1`, with `scripts/test_head_plc_arm.ps1` on the fake sidecar's model clock. Not written, with the step that owns each: the Reset dialog on the page, `Invoke-HeadInitPlc`, the keep-open of the window for the Reset route, `SET_COUNT` from the server, the auto-raise, the unticked stop, `head.reset_declared` and the parked pair's declaration (S11d and S11e). Arming does not let the gantry move or a Z go down: the Reset declaration that sets `r8ok` is not written, so every grant under plc is still refused `r8_undeclared`. Decision 22 stays pending, decision 17 is decided (option A), decision 16 is not decided, decision 15 stays option A. `vendor-udp` is unchanged, no stop-path function is edited, `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-04 (step S11d).** S11d is S11 part 3, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S11d). Written, under `plc-sim` and `plc-bench` only: `Invoke-HeadInitPlc` (section 4.2, second half) with its plc branch in `Invoke-HeadInit`, the keep-open of the Reset window, the Reset dialog and the `declared` and `r8_look` answers, the declarations (decision 15, option A, with `SET_COUNT 0`; decision 17, option A, the parked pair's look), `head.reset_declared`, `nozzle_not_declared` on the homing route and `/api/head/z-home` before any gantry MOVE, the auto-raise with its DONE bound (margin 2000 ms, section 2.5), the assisted raise (off: `plc.abort_run_on_max_mm` is null), the `CFG_Z_LIMIT_LO` source, a minimal `/api/status.head_plc`, `scripts/test_head_plc_init.ps1` on the fake sidecar's model clock, and `scripts/test_head_plc_reset_dialog.mjs` for the page's dialog (a stub DOM, not a browser). Not written, with the step that owns each: the E-stop proxy keyed on the events, the suspect state and the full status block of section 8.1 (S11e). A suspect nozzle is treated as known until then. Decision 15 and decision 17 are option A, decided; decision 16 is not decided; decisions 20 and 22 stay pending. [Superseded in place by step S11e, for the sentence "A suspect nozzle is treated as known until then": see the S11e status below.] `vendor-udp` is unchanged, no stop-path function is edited, `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-04 (step S11e).** S11e is S11 part 4, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S11e). Written, under `plc-sim` and `plc-bench` only: the suspect state of section 4.5 in `headplc.ps1` (marked by a BOOT_COUNT change, a link loss, an abort seen with a Z move in flight, a lost Z move and an E-stop proxy event; cleared only by a Reset declaration); `Note-HeadPlcEStopEvent` and its ~~seven~~ six [corrected in the code commit of step S11e: six, two in `Test-GantryHealth` and four in `Sync-Hardware-State`; the count of seven was this entry's own miscount, and the code and its test say six] guarded calls in `Test-GantryHealth` and `Sync-Hardware-State`, keyed on the events and not on `gantry.zmc_lost_stops`; the `SUSPECT` line, sent when the mask differs from the sidecar's, after a sidecar restart and before every `TOK`, and read back from `ST`; `z_known`, `z_unhomed` and `z_homed` as in section 4.1; `Get-NozzleWorkGate` and `Test-HeadPlcCountValid` counting a suspect nozzle as unconfirmed; the Reset dialog's line for a suspect nozzle (Persian, pending the owner's native review); `head.z_suspect` and `suspect_cleared` on `head.reset_declared`; the suspect fields of `/api/status.head_plc`; the fake sidecar's suspect mask; `scripts/test_head_plc_suspect.ps1`. **This edits two stop-path functions** (`Test-GantryHealth` and `Sync-Hardware-State`) by adding guarded calls and nothing else. Not written: persisting the mark across a server restart, the rest of the status block of section 8.1 that is not about suspect, and any off switch for the proxy (decision 12 is pending, and G0(a) and G0(b) are unanswered). Decision 15 and decision 17 are option A, decided; decision 16 is not decided; decisions 20, 22 and 12 stay pending. `vendor-udp` is unchanged, `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-04 (step S14b).** S14b has no row in the table above (as S9b to S9d and S10b to S10d had none); its scope is the list of items that the S14 entry and addendum record as open, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S14b). Written, under `plc-sim` and `plc-bench` only: `Test-HeadPlcValveDrop` (the configured policy is `drop`); the valve step of `Invoke-HeadInitPlc` with an empty kept list under `drop` and the result field `valve_policy`; `Get-HeadResetKeptNozzles` answering no nozzle under `drop` (one guarded line at the top of its `try`; the vendor path is byte-identical); `Get-HeadPlcValvePolicyStatus` and the `valve_policy` field of `/api/status.head_plc`; the page line (a header badge and a line of the Reset dialog, with its four variants, Persian pending the owner's native review); and the tests, including a new page test, `scripts/test_head_plc_valve_policy_page.mjs`. Confirmed, with nothing to write: `Invoke-HeadPlcArm` has called `Test-HeadPlcValvePolicyReadback` at step 9 since S11c, and the pin of S14 has been live since then. **Stays recorded and is not strengthened:** the readback for `hold` is weak (a 0 reads the same after a hold ARM, at the ladder default and when the config write never landed). `drop` is still refused unless `gates.G3` is `pass` (pending decision 12), the committed gate says `open`, and so none of the drop branches can run on this machine; the tests reach them against a fake sidecar. Decision 1 and decision 12 are not decided, decision 16 is not decided, decisions 15 and 17 are decided (option A each). `vendor-udp` is unchanged, no stop-path function is edited, `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.

**Status, 2026-11-03 (step S15).** S15 writes the whole row, and its entry is `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S15). Written: `smt-link/src/head_backend.rs` (the reader of `head-backend.json`, four readings: no file, `vendor-udp`, a name beginning `plc-`, and a file the console cannot understand); `smt-link/src/soft_stop.rs` (`run_soft_stop`: the steps of `encode_soft_stop_all` in their order, the backend read only when the first head step is reached, the head step refused on a PLC reading, every step attempted, the legs and the line built from the result); `smt-contract/src/stop_legs.rs` (`StopLegs`, the optional part); `console.rs`'s `POST /api/stop` calling the runner, with a `stop_legs` field in `GET /api/status`. With no file or a `vendor-udp` file the four datagrams, their order and the console's two lines are what they were, word for word. **Not done, and not in the row:** the console's other routes to the head (`reset`, `parameters`, `z_zero`, raw to the head) are not refused under a PLC backend; and the console has no stop for the head PLC, so under a PLC backend its STOP does not stop the head (decision 16, not decided; the code says "pending decision 16"). A file that is present and not understood leaves the head `106r` sent: that is the opposite fail direction from the lamp's, taken on purpose and listed in the entry for the owner to confirm. Nothing here passes a gate.

**What runs end to end in CI.** Under `plc-sim`, everything through S13 runs in CI in two halves, because machine_sim
runs on a model clock and the mock in real time (§1.4):

- **On the model clock:** the server, the cycle and the gantry token, with **machine_sim's ZMC stand-in behind
  Zmc-Exec** for the gantry and the Z-down gate, and the **fake sidecar** for the head, mirroring its Z counts into
  machine_sim's lift model so that machine_sim's monitors see them.
- **In real time:** the real sidecar against `mock_plc_serve.py`, and the real C# stop leg against the same mock. These
  assert order, not time.

The model checker (§5.3) drives the real arbiter class and joins the two halves' assumptions. On a dev PC with no
stand-in, `plc-sim` refuses Z-down. At the bench (`plc-bench`), the server lowers no Z, and Z-down goes through
`plc_bench.py` (§12.18).

---

## 11. Risks, what stays unproven, and the docs-first entry

### 11.1 Risks

| Risk | Mitigation, or why it stays |
|---|---|
| A main-thread stall longer than the lease timeout trips the head mid-pick. | By design: it fails toward a watchdog stop in an uncertified PLC, which is not a safety function (residual 11). Sized from `server.main_gap` data measured between lease points. The stop-serving waits renew the lease (§2.4). |
| A wait that does not serve the stop (a new one, added later) lets the lease lapse. | The static test that every stop-serving loop reaches Step-HeadPlcLink. A new long wait without Test-StopRequested already breaks the project's stop rule. |
| The clone serves fewer than 4 connections. | G5. F1 is a decision. |
| `?VP_SPEED(2)` does not read 0 on a still follower. | UNKNOWN. If it fails at the bench, the Z-down gate refuses for ever (it fails closed). A bench check comes before S16. |
| Run-on after an abort outlasts the abort hold (§3.4). | Run-on outlasts the hold: the move takes reason 4, a latched stop. T8 and T15 measure it. |
| Run-on passes the end of an aborted up move. | The assisted raise is off until T8 sets `abort_run_on_max_mm` (§4.4). |
| The UDP nudge is lost. | The sidecar also bumps its generation on HL1 `STOPPED` and on an observed STOP_EPOCH advance, and the PLC refuses motion under STOP_LATCHED. |
| The PLC's count is wrong after an E-stop. | Residual 10. The proxy marks every fitted Z. G0(a) and G0(b). |
| Parked nozzles 5 and 7 are not where the operator declared. | Residual 12. A person's look each Reset. §12.17. |
| Something other than this server commands the ZMC (ZDevelop, a stray tool). | Not covered. The backstop is in this server only. Residual. |
| The vendor board's X/Y pulse wiring is still connected (two line drivers). | Out of software scope (`docs/HARDWARE-FINDINGS.md` §12.1). Under `plc`, gantry-board init is refused while the ZMC is connected. |
| The Rust console's 106r goes to a burned board. | S15, plus a residual until then. [Written in place by step S15: the console no longer sends the head `106r` when the backend file says a PLC backend, and says that nothing stopped the head. The console's other routes to the head are still open (S15 entry, open item 1), and the console has no stop for the head PLC (pending decision 16).] |
| The upper lamp is dark under plc. | Recorded. Affects vision. G3 and hamed. |
| The parity of the C# and Python verdicts drifts. | Hash-pinned vectors with a named regeneration script. |
| A SEQ that a previous sidecar left written but not consumed is taken at the PLC's next scan, before the PLC arm sequence can stop the PLC, and may have run (§2.3, §4.2 step 5). | Open: how the sidecar clears it and what outcome it reports, to be recorded before S11 merges. Until then the sidecar keeps refusing and the PLC arm sequence refuses with `head_plc_unresolved_command`. Reset does not clear it, so that refusal's "press Reset" does not resolve this case. [Written in place by step S11b, as decision 22 option A (pending, section 12.22): the sidecar waits for the PLC to consume the SEQ, reports it consumed with an unknown outcome, marks the Z axes of its mask suspect, and clears it ~~only on a RESOLVE that names the SEQ~~ [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 35): that was false. A RESOLVE that carries `seq=` must name the SEQ held (else `seq_mismatch`), and a RESOLVE with no `seq=` clears it too. The clearing rule is not changed; whether to require `seq=` is part of decision 22 and awaits the owner.] The risk stays: the SEQ may have run before it was reported, and the sidecar does not read what it did. The arm sequence that sends RESOLVE is step S11c.] |
| The other team changes `PlcLink.send_stop()`, `resolve_stale()` or `open()`. | `HeadLink`'s overrides are pinned by a test against the real `resolve_stale()`, and by a test that no D140 write precedes the contract check (mock with `wrong_layout`). Each fails on a change. |

### 11.2 What stays unproven until T13, T18 and the G-gates

- **T13:** that the gantry-board and ZMC stop frames leave the PC with no added delay when the PLC is unreachable or in
  STOP, and the absolute Fire → send time on PS 5.1 x86.
- **T18** (the full best-estimate program, the last bench card before host integration): that module B behaves as the
  mock does (reason 4, run-on, the 7.2 window), and that the CAPS ceilings are right.
- **T8:** the run-on after an abort, which sets `abort_run_on_max_mm` and enables the assisted raise.
- **T15-14, R8:** whether nozzles 5 and 7 can move at all.
- **T17:** retention, which decides R7 and P2/P3.
- **G0:** E-stop reach and Z fall (and so residual 10).
- **G1:** the burn cause found, or every old-chain part in the head path (the old drivers, wiring and supply, the new
  SAMSR motors, their cables and connectors) treated as untrusted and replaced (`docs/HEAD-PLC.md` §1.2).
- **G2:** header voltage and pinout.
- **G3:** valve state on stop (hold or drop), the lamp, and the target state.
- **G4:** concurrent axes and exact counts. Until G4, "Z at 0 by PLC count" has no measured meaning.
- **G5:** 3 host connections plus GX Works2.
- **G6:** the ack, heartbeat and watchdog ladder; decision A implemented as here; the stop path shown not to block (T13).
- **G7:** docs-first, and the stop and E-stop arrangement decided. Its software half is §12.16; its hardware half
  (`docs/HEAD-PLC.md` §3.7) stays open, and §12.16 alone does not meet this clause.
- **G8:** first-motion conditions.

### 11.3 Outline of the docs-first SAFETY-RESIDUALS entry (step S0)

`## 2026-11-02 (design, software only, nothing fitted) — head backend selection and head-PLC host integration: the design is recorded before its code, a software stop reports an outcome per controller, and fitting stays NO-GO`

- **What changes.** Software design only. No hardware change. Fitting stays NO-GO (G0 to G8).
- **The new stop model.** Three legs, an outcome per leg, and the `acknowledged` count.
  - This closes "nothing models a stop accepted by two of three controllers" **in code**, once steps S4 and S6 land: at
    most 1 of 3 on vendor and 2 of 3 on plc.
  - It does not close it physically. An acknowledgement is a latch read back (the PLC leg) or a return code of 0 (the
    ZMC leg), not a measurement that anything stopped.
- **The new interlocks** (gantry token, Z-down gate, strict and pending beliefs): interlocks in software and in an
  uncertified PLC. **Not a safety function.**
- **Deliberate differences from vendor behaviour under plc**, each named:
  - unknown Z is believed down;
  - a Z with a queued or in-flight move is believed at the deeper of its old and target heights;
  - the height is recorded at DONE with COUNT_VALID;
  - Reset uses SET_COUNT by operator declaration, because HOME is reserved, and **no home sensor confirms the top**
    (§12.15: hamed's decision, still open. The entry describes the recommended option and records no choice; his
    choice goes in a new entry before S11 merges) [decided 2026-11-03, option A; see §12.15];
  - nozzles 5 and 7 are parked, on a person's look (§12.17);
  - blow, purge, z-zero-here, z-timing and the upper lamp are not available;
  - the stop core's Y2 relink is not under the gantry token.
- **Deviations from `docs/HEAD-PLC.md`, amended in the same step:** §4.6 (no translator behind Send-Head-Udp; the door
  shares #3; the ICMP gate becomes Get-HeadPlcProblem, Invoke-HeadInitPlc instead of synthesised reports, HL1
  `RESTART`, the tests list narrowed), §4.7 (connections), §4.4 and rule H3 (the leased heartbeat, §7.1), H12 (two
  deviations: the parent-death STOP_REQ on #2, and `Fire()`'s single first write with the keeper's second write only
  if needed), H15 (the stop generation moves on a loopback nudge, so the window is wider than the microseconds H15
  states, §6.3; noted under H12), §4.8 (its closing sentence superseded by the §10.5 amendment), §9.2 (its host-integration bullet marked
  superseded, pointing to the §10.5 amendment), §10.5 (the software may be written and
  tested now, the machine after the gate, except the stop-only `plc-t13` mode). `head-plc/INTERFACE.md` §4.8 gets
  one-line notes under H3 and H12.
- **`gantry.zmc_lost_stops = false` under plc:** the head stays armed, and every Z is suspect (§4.5). [Written in place by step S11e: the proxy marks every fitted non-parked Z on a ZMC loss whatever the flag says; the head stays armed.]
- **Residuals restated, not softened:** 1 to 13 and the carried open items, as in this document's opening block,
  including the PLC-specific ones.
- **Owner decisions referenced:** A (2026-11-02 12:10:25 UTC).
- **Open decisions** listed with §12's recommendations, including the software half of the stop and E-stop
  arrangement (§12.16). SAFETY-RESIDUALS :5343 and :5411 list the arrangement as open; its hardware half (outstanding
  decision 2 of the 2026-11-01 entry, `docs/HEAD-PLC.md` §3.7) stays open and is not decided by §12.16.
- **The gate markers** `head-plc-gate:begin` / `head-plc-gate:end`: placed around the future GO
  entry's body, which stays empty until S18.

---

## 12. Open decisions for hamed (each with a recommended option)

1. **Vacuum on stop: hold or drop.** Recommend **hold** (the current behaviour) until G3 defines the target state.
   Drop is built and refused behind the gate.
   - **Status, 2026-11-03 (step S14):** not decided. S14 writes `hold` as the default and `drop` behind the gate, labelled "pending decision 1" in the code. `drop` is refused unless `gates.G3` is `pass`, and the committed gate says `open`, so nothing runs it on this machine. Decision 12 (the per-gate record) is what would let a `pass` exist.
   - **Status, 2026-11-04 (step S14b):** not decided. S14b writes what `drop` does once it can be resolved (no nozzle kept open by the Reset, the held list emptied on a readback of 0) and the page line that shows the policy, all labelled "pending decision 1" in the code. Nothing runs `drop` on this machine: the gate still says `open` for G3. The readback for `hold` stays weak and is recorded as such.
2. **R7 and the heartbeat.** Recommend **P1 + P4 + a 30-minute session cap in `plc-bench` only**, and **P2** (move
   HOST_HB to a range proven volatile) after T17. Do not run the heartbeat until P4 is recorded. The cap never applies
   in production.
3. **The PLC address.** Recommend a **dedicated /24**: never the ZMC (192.168.0.0/24), gantry (192.168.1.0/24) or head
   (192.168.2.0/24) subnet, and never 192.168.2.116. hamed sets it at the bench under R8, in GX Works2 on a direct
   cable. The `plc-bench` and `plc-t13` modes already refuse a `plc.host` inside those three /24s (§1.4), so choosing
   one of them needs a design change recorded docs-first, not only this decision.
4. **The lease and watchdog numbers.** Recommend keeping 1500 ms (lease) and 500 ms (bench watchdog) **until** two weeks
   of `server.main_gap` rows, measured between lease points, exist. Then set the lease to max(p99.9 gap × 3, 500 ms) and
   the watchdog to at least the lease plus 200 ms.
   - **Status, 2026-11-03 (step S8b).** Measured on the working copy, pwsh 7.4.14 on Linux, with the real lease functions and a stub socket: idle passes give a largest gap of 265 to 267 ms; one 5.0 s request with no lease point gives 5 211 to 5 213 ms, against `lease_timeout_ms` 1500; the same request as a stop-serving wait gives 260 ms. The 1500 ms is not changed. The figure is a residual in `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S8b).
5. **The bottom-camera centring allowance under plc.** Under strict top, a nozzle lowered to focus height (:11824)
   blocks all gantry moves, including the centring move (`travel_jog_mm` 2 mm, :6365). Recommend **no allowance**: raise,
   move and lower again. Allowing a 2 mm move with one nozzle down is a **weakening**, so it is his.
    - **Status, 2026-11-03 (step S10).** Implemented as the recommended option, no allowance, ~~labelled "pending decision 5" in the code~~ [Corrected in place 2026-11-05 (combined review, docs group, item r1-78): no code carries that label. There is no allowance in the code for a label to sit on; the only mention is a comment in `head_link_service.py` ("labelled pending"). Decision 5 stays open and is not a defect]. Under `plc` the centring move needs the gantry token, which is granted only when every fitted Z is at 0 by count, so the route raises, moves and lowers again. This is the recommendation carried into code and is not a decision; the weakening is still his to accept, and the step S10 entry records it as a residual.
    - **Status, 2026-11-03 (step S10b).** Unchanged: no allowance, ~~labelled "pending decision 5" in the code~~ [Corrected in place 2026-11-05 (combined review, docs group, item r1-78): no code carries that label, see the S10 status above]. Under plc the centring move still needs G, which S10b now requests, so the route still raises, moves and lowers again. Decision 5 is not decided, and its weakening is still his to accept.
6. **`z_top_tolerance > 0`.** Recommend **0** (exact count 0). Any tolerance is a weakening.
7. **Writing STOP_REQ on a mismatched layout.** Recommend **write, with the verdict capped at SENT NOT CONFIRMED**. A
   stop to the wrong layout is less harmful than no stop to a PLC that may be driving axes. The alternative is not to
   write.
8. **The E-stop input.** Recommend mapping the E-stop state to a ZMC input (24 are unread), so a press is recorded and
   counts are marked suspect exactly rather than by proxy. This is a hardware and wiring decision that G0 as worded does
   not contain: G0(a) only measures what the E-stop removes on the head and decides no rewiring. It needs its own
   docs-first entry in `docs/SAFETY-RESIDUALS.md` before any wire is changed.
9. **The T13 window and the T13-04 limit.** Recommend a 120-minute window, the operator named, and the limit for "stop
   frames leave the PC" set from the vendor-path measurement taken in the same window.
   - Open, with no recommendation: how `docs/HEAD-PLC.md` §7, rule R4 of `docs/HEAD-PLC.md` §6.1 ("Bench work on a
     separate laptop", repeated as R4 in `head-plc/bench/BENCH-FA.md` §3), the verdict in `docs/HEAD-PLC.md` §1.1 for
     bench evaluation of the board alone ("Use a separate laptop, not the machine PC") and the single rule of
     `head-plc/bench/BENCH-FA.md` ("nothing of the machine connected", which names the machine computer and the
     machine network) read for the T13 link to the machine PC. No T13 window is committed before hamed records his
     reading, and in any case not before Part A is done and G1 to G3 have passed. Also open: whether `plc-t13` should
     then also require G1 to G3 recorded as `pass` in the gate file, which it can check only once per-gate records
     exist (§12.12, §1.4).
10. **A windows-latest PS 5.1 CI job.** Recommend **yes**, for a subset. It is the only way to compile the C# with PS
    5.1's own csc and run the tests under PS 5.1, which catches the C# 6 and PS 7-only constructs the static guards of
    §9.3 do not list, before they reach the machine.
11. **Y4/Y6 (T15-14).** Recommend keeping nozzles 5 and 7 refused until T15-14 resolves the COM2 collision. R8 stays as
    written.
12. **The gate flip.** Recommend flipping only per gate, with evidence links in HEAD-PLC-GATE.json, and the overall
    verdict only when G0 to G8 are all `pass`.
13. **F1, an interleaved heartbeat on #1 for a 2-channel clone at the bench.** Recommend **no**. If G5 shows fewer than
    3 connections, stop and decide then. F1 weakens H3, because a stalled queue would also stall the heartbeat.
14. **The upper lamp under plc.** Recommend accepting a dark upper lamp until G3, rather than wiring a spare PLC output
    outside the contract.
    - **Status, 2026-11-03 (step S13):** not decided. S13 writes the refusal (`lamp_no_driver`) and the page's notice, labelled "pending decision 14", and gives the lamp no driver. The upper lamp stays dark under `plc` until G3 decides the target state.
15. **Z home confirmation: sensor or declaration.** The vendor head reset confirms each nozzle by its home-sensor report
    (z1..zN) and marks the rest `z_unhomed` (:1937 onward). Under `plc`, a nozzle becomes `z_homed` only by
    `MOVE_ABS 0` to a commanded count, or by the operator's tick followed by `SET_COUNT 0`. Removing a sensor check
    needs his explicit decision.
    - **Option A (recommended until G0 and the T-cards):** declaration, as designed, labelled "declared at top by
      operator", with residual 13.
    - **Option B:** confirmation by `Z_HOME_RAW` (D123) once G0 or a T-card measures its polarity per axis. Then
      `z_homed` additionally requires the home bit, and a disagreement refuses the token.
    - Whichever he chooses is recorded in a new `docs/SAFETY-RESIDUALS.md` entry, dated when he chooses, before S11
      merges. The S0 entry lists it as open and is not edited.
    - **DECIDED 2026-11-03 02:52:56 UTC: option A**, the operator's declaration, "declared at top by operator", with
      residual 13. Recorded in the `docs/SAFETY-RESIDUALS.md` entry "2026-11-03 (owner decision, software only, nothing
      fitted) — decision 15". Option B was not chosen; choosing it later needs its own entry first. This does not decide
      16 or 17, and 17 must still be recorded before S11 merges.
16. **The stop and E-stop arrangement for the head** (open in `docs/SAFETY-RESIDUALS.md` :5343 and :5411, and part of
    G7). This item is its **software half only**: this design implements one software arrangement, and it is his to
    accept. The hardware half (outstanding decision 2 of the 2026-11-01 entry: the E-stop contact in series with a
    contactor on the head driver supply, `docs/HEAD-PLC.md` §3.7) stays open and is not decided by this item, and G7's
    second clause is not met by this item alone. **Recommended:**
    - The PLC leg goes first in both stop orders. It is a non-blocking write on the server's pre-opened #3.
    - The door and the main thread share #3 through `Fire()`. `Fire()` runs before the door's lock, sends the nudge
      before the stop bytes, and coalesces a contended send.
    - On parent death the sidecar writes STOP_REQ once on #2, as an extra beside watchdog starvation. #2 is idle once
      the parent is dead, while #1 may be mid-transaction (a deviation from H12, §7.3).
    - `Fire()` writes STOP_REQ once, and the keeper sends the second write only if needed, after reading the reply (the
      condition is pinned in S5), where H12 writes twice before any read (a second deviation from H12, §2.1).
    - `Fire()` sends the nudge before the stop bytes. That is send order only, so H15 is not met: until the sidecar has
      read a stop signal (the nudge or, if the nudge is lost, the HL1 `STOPPED` line or an observed STOP_EPOCH
      advance), and for any write it has already started, a command issued before the stop can still reach the PLC
      after it, over a window wider than the microseconds H15 states (a departure from H15, §6.3).
    - Active watchdog starvation is the backstop for a host that stalls, and for one that dies it is the primary
      stop, with the parent-death write as an extra (§7.3); it does not cover a host that keeps renewing the lease
      while misbehaving, and it is unproven until G6 (residual 11).
    - The vacuum on a stop is decision 1 (§12.1), which this item does not decide.
    - The E-stop stays the only stop known to reach all three controllers. What it removes on the head today is
      for G0(a) to measure, and nobody has measured it yet; G0(a) decides no rewiring. Whether it should also cut the
      head driver supply is the hardware half above, which this item does not decide. Mapping its state to a ZMC input
      is decision 8 (§12.8).
    - **Alternatives:** a separate door session on a fourth connection, as `docs/HEAD-PLC.md` §4.6 has it (it costs G5's
      GX Works2 slot); or no parent-death write (the watchdog alone); or `Fire()` writing STOP_REQ twice before any read,
      as H12 has it (§2.1).
    - **Not an alternative to this item, and not decided by it:** the hardware half, the E-stop contact in series with
      the coil of a contactor that cuts the head driver supply (`docs/HEAD-PLC.md` §3.7). It is hardware, needs a
      qualified electrical review and its own entry first, and stays open whichever software arrangement is chosen.
    - **Open, with no recommendation:** whether a loss of #3 while armed should enter a safe state, as a loss of #1
      does (§2.8).
    - **Status, 2026-11-03 (step S6).** Step S6 implements this item's software half under `plc-sim` and `plc-bench`, labelled "pending decision 16" in the code, with the three departures recorded in the S6 status of section 6.2. Decision 16 is not decided by S6, and neither is the hardware half: G7's second clause is not met by this item alone, as before.
    - **Status, 2026-11-03 (step S8b).** The parent-death STOP_REQ on #2 is written as the recommended option above, once, while ~~the PLC is armed~~ [Corrected in place by the regression review fixes, group sidecar, 2026-11-06 (rank 12): the sidecar's cached armed flag is set, see §7.3], and labelled "pending decision 16" in `head_link_service.py`, in `headplc.ps1` and in `webui-server.ps1`. S8b does not decide 16.
17. **R8 nozzles 5 and 7 under plc.** With `nozzle_count` 8, no move allowed on axes 4 and 6 (R8) and no SET_COUNT on
    them (this design's choice), they could never be `z_homed`, and the gantry token would never be granted.
    - **Option A (recommended):** parked. No motion, no SET_COUNT and no place in a plan. They are excluded from the
      token's `z_homed` set only while a host-side "at top" declaration from the current Reset is in force.
    - **Option B:** allow `SET_COUNT` on axes 4 and 6, so that they can join the token set with their moves still
      refused until T15-14. R8 does not stand in its way, because SET_COUNT writes only the module A mailbox and no
      channel word (`docs/HEAD-PLC.md` §11.5 and the 2026-11-02 review entry in `docs/SAFETY-RESIDUALS.md`).
    - Physically locking nozzles 5 and 7 up, or removing them, makes A's declaration a formality.
    - **Status, 2026-11-03 (step S9).** Planned: the sidecar's `REQ` refusals and `headplc.ps1`'s parking test implement option A, labelled "pending decision 17" in the code. S9 does not decide 17. [Superseded in place: the refusals and the parking test are written in the code commit of step S9, as option A labelled "pending decision 17"; decision 17 is still not decided.]
    - **Status, 2026-11-03 (step S9b).** Sites 4 and 6 refuse nozzles 5 and 7 with `nozzle_r8_parked`, under option A labelled "pending decision 17" in the code. Decision 17 is still not decided: option B is not implemented, and the parking holds only while the current Reset's declaration is in force.
    - **Status, 2026-11-03 (step S10b).** The server sends `r8ok=` from `$script:headPlcR8Declared`, which no code sets until step S11 writes the Reset declaration. So `r8ok=0` is sent, and every grant under plc is refused `r8_undeclared` until then. Implemented as option A, labelled "pending decision 17" in the code. Decision 17 is still not decided.
    - **Status, 2026-11-03 (step S11).** Not changed by step S11, which is partial. The Reset declaration that sets `$script:headPlcR8Declared` is still not in the code, so `r8ok=0` is still sent and every grant under plc is still refused `r8_undeclared`. Option A's parking of nozzles 5 and 7 is unchanged. Decision 17 is not decided.
    - **Status, 2026-11-04 (decided).** Option A, chosen by the owner on the decision card of 2026-11-04 03:20:37 UTC. Option B is not chosen. The status lines above that say "not decided" or "pending decision 17" were true when written, and this line supersedes them. The code has behaved as option A since steps S9b and S10b. The Reset declaration that sets `$script:headPlcR8Declared` is still not written (step S11 open item), so `r8ok=0` is still sent and every grant under plc is still refused `r8_undeclared`. Recorded in `docs/SAFETY-RESIDUALS.md` (2026-11-04, decision 17). [Superseded in place by the step S11d status below: the Reset declaration is written.]
    - **Status, 2026-11-04 (step S11d).** The Reset declaration is written. `Invoke-HeadInitPlc` sets `$script:headPlcR8Declared` from `r8_look=1` (or from both nozzles ticked), and a BOOT_COUNT change or a link loss clears it. So `r8ok=1` is sent after a declaring Reset, and the `r8_undeclared` refusal is lifted for the gantry token. It does not lift the other refusals of section 5.2. The E-stop proxy event is not yet a trigger for clearing it (step S11e). [Superseded in place by step S11e: the proxy event is a trigger; see section 3.4.] Nozzles 5 and 7 still take no move and no `SET_COUNT`. Option A, decided; labelled "decision 17, option A" in the code.
18. **Z-down at the bench.** Recommend that **the server lowers no Z in `plc-bench`** (the existing
    `z_down_no_gantry_state` refusal holds, because no ZMC exists), and that bench Z-down goes through `plc_bench.py`.
    The alternative is a named, docs-first "no gantry exists" rule for `plc-bench`, guaranteed by the evidence latch. It
    would let the server lower a Z with no gantry check, which is a weakening, so it is his.
19. **`gantry.zmc_lost_stops` under plc.** Recommend **true** (the default), so a ZMC loss stops the head too. With
    `false`, the head stays armed while the ZMC is gone (§4.5).
20. **`/api/head/z-zero-here` under plc.** Recommend **refused**, with a pointer to the Reset tick (§4.7). The
    alternative routes it to `SET_COUNT 0` when armed, with a `head.reset_declared` row. That is a second declaration
    path outside Reset, so it is his.
    - **Status, 2026-11-03 (step S11).** `/api/head/z-zero-here` is refused under `plc` as the recommended option, with `head_plc_z_zero_use_reset`, labelled "pending decision 20" in `webui-server.ps1`. The alternative, routing it to SET_COUNT, is not written. Decision 20 is not decided.
21. **Bounded waits that hold a caller.** Owner decision A's entry says that the caller is never held for the PLC's
    round trip. In this design that holds for the cycle executor and the stop core. A manual route waits for its ticket
    through `Wait-HeadPlcTicket`, bounded at 1500 ms and serving the stop on every iteration (§2.4), and the PLC arm
    sequence waits, bounded and serving the stop, for its tickets (§4.2); the raise and declare sequence that the
    homing and z-home routes run (Invoke-HeadInitPlc) waits for its tickets the same way, bounded (§4.2) and serving the stop. Those
    callers are therefore held up to their bounds.
    - **Recommended:** keep them as designed.
    - **Alternative:** a route answers `queued` at once, and the page follows the ticket.
    - Either way it is his to accept or refuse; decision A itself is not re-asked.
22. **A SEQ that a previous sidecar left written and not consumed (section 11.1).** At its first link-up the sidecar can find `MB_SEQ = next(ACK_SEQ)`: a commit word the previous process wrote and the PLC has not yet taken. A scanning PLC takes it at its next scan, outside any stop of ours. The sidecar read its opcode and its axis mask and not its AX_CMD words, so it cannot re-drive it and cannot know what it did. Created by step S11b; the owner has not decided it.
    - **Option A (recommended, implemented, labelled "pending decision 22"):** the sidecar refuses every command (`unresolved`) until the PLC's own ACK_SEQ reaches the SEQ in an ordinary status poll. It then writes `UNRESOLVED seq=S op=OP id=none state=consumed outcome=unknown ack=<ACK_STATUS name> axes=<mask>`: consumed, and what it did is unknown. The PLC's word says accepted or rejected, and it does not say what moved. It goes on refusing until a `RESOLVE` clears it: the Reset route sends `RESOLVE id=N seq=S` with the SEQ the dialog showed to a person. [Corrected in place by the combined review fixes, group sidecar, 2026-11-05 (item 35): the sidecar does not require the `seq=`. A `seq=` that is present must equal the SEQ held (else `REFUSED why=seq_mismatch`); a `RESOLVE id=N` without it clears the SEQ as well. The false statement was that only a RESOLVE that names the SEQ clears it. The clearing rule is not changed here. Whether to refuse a nameless RESOLVE (`why=seq_required`) is part of this decision, and the recommended option is to refuse it: the only production caller sends the SEQ, and a nameless clear could clear a SEQ the operator was never shown.] RESOLVE then clears it, re-adopts `next_seq = next(ACK_SEQ)`, marks the Z axes of the lost command suspect (the sidecar's own `suspect_lost`, OR-ed into the server's SUSPECT mask), and answers `outcome=lost_consumed`. The suspicion ends only with an accepted SET_COUNT that names the axis. A PLC restart voids the SEQ, as plc_link already voids an unresolved command.
    - **Option B:** clear it as soon as the PLC consumes it, with no operator act. A person is not told that a command ran, and a motion that may have run is not put in front of them.
    - **Option C:** never clear it in the process. A sidecar restart classifies it again (MB_SEQ then equals ACK_SEQ, so "consumed"). It is the simplest and the most conservative, and it means the Reset route cannot resolve it, and the Reconnect route is refused while the machine is armed.
    - **Not decided.** The code does option A and says so where it is written. Changing to B or C changes the sidecar's clearing rules and their tests, and no other file.

---

## Appendix A. Anchors re-verified, and where the design departs from a reviewer's wording

Every finding of the review of the chosen design (§0.5) was verified against the worktree at `2ce7b0b`. Evidence that
supports the fixes:

- Test-StopRequested (:7963) and the Wait-* loops never call the tick, and the tick runs only from the main loop
  (:11930).
- INTERFACE §5.2 says CLEAR_FAULT and ARM are refused with HOST_SILENT, and that the watchdog runs in every state.
- The Reset route calls Invoke-Arm before the head init (:10396-10404, then :10476), and Enable-Drives → Lock-Gantry →
  CONNECT (:2517, :2553).
- The door preamble (:8717-8729) defines no `headBackend`, and the door's head frames are unconditional (:8795-8809).
- `Move-NozzleZ` refuses on `head_needs_reset` (:6585).
- The loader comment at :3167-3169, the first Try-ConnectZmc at :718, and the `$readOnly` allowlist (:9632).
- Stop-Ours's `*$root*` test (`Launch-SMT-Studio.ps1:361`).
- `python3 -I` 3.13 reproduced both the import failure and the `-m unittest <path>` failure.

The second pass over the fixes (§0.5) re-checked each one against the code at `2ce7b0b`. What it checked, beyond the
list above:

- Try-ConnectZmc is called at :718, :9287, :9421 and :9530 (Invoke-Supervision's direct call), four sites in all.
- `scripts/test_supervision.ps1:421-430` checks each name in `$homingFns` by text (Get-TopText), not transitively.
- `Add-SentinelFrame` (:8755-8760) is the only place that counts a door frame, and Invoke-SoftwareStop (:7722-7725) files
  every entry whose `ok` is not `$false` as sent.
- Invoke-Arm releases the halts and sets `armed` at :2700-2703, and keeps the head armed when only its gantry half fails
  (:2713-2716).
- Invoke-HeadInit's rx check (:1941-1942) precedes its first `Send-Head-Udp`, which test_board_reports (13) pins.
- `PlcLink.__init__` takes `autostart_threads` and `external_heartbeat`. `send_command` checks the stop generation as
  "the last look before the first byte" and leaves the overtaking write to the PLC's STOP_LATCHED refusal.
  `_stale_reason` makes any command issued before a stop stale.
- `scripts/sim/machine_sim.ps1:968` replaces Send-Head-Udp, and its clock is its own Get-MonoMs.
- `index.html:3432-3434` name "برد هد" in three ZMC-loss stop texts.

Five fixes were applied in a form that differs from a reviewer's wording, without weakening them:

- **The ARM button under `plc`.** The ARM button under `plc` does not simply refuse unless the PLC is armed. Invoke-Arm **runs** the PLC
  arm sequence (§4.2) itself, first in its body, and it refuses with "press Reset" when that sequence needs an operator
  act (a restart to confirm, a stale command to resolve, **a latched FAULT to clear**) or fails. It still never prints
  "head live" unless ST shows the PLC armed. The reason: the watchdog trip after every disarmed period is the PLC's
  designed rest state, and requiring a full Reset, with its homing sweep, to leave it would cut against the owner's
  one-button preference with no added hazard guarded. A FAULT is different: under reset≠fault-clear it is cleared
  only by the Reset, whose dialog shows it. That part follows the reviewer's wording exactly. [Written in place by step S11c: the ARM button answers with the refusal's own code (`head_plc_unresolved_command`, `head_plc_restart_unacknowledged`, `head_plc_not_armed`, and the rest of section 4.2), and `head_plc_not_armed` when the refusal carries none.]
- **Where the PLC branches sit.** "Invoke-HeadInitPlc before the sweep in a plc-only branch" is realised as two halves in the pinned
  vendor order: the PLC arm sequence inside Invoke-Arm, and the raise and declare sequence inside Invoke-HeadInit's
  early branch. No new branch sits between the rx check and Invoke-Arm, so `test_board_reports.ps1` (13) holds
  unchanged.
- **The token mechanism.** Both offered mechanisms are used: `TOK want=G` polled by the executor, and `REQ want=Z` granted
  atomically on receipt.
- **The resolve_stale variant.** The "resolve_stale variant" is a `PlcLink` subclass in the sidecar that overrides
  `send_stop()` to report the STOPACK verdict. plc_link's own `resolve_stale()` then runs unchanged, because
  `head-plc/` belongs to another team.
- **What the gate hash covers.** The hash covers the body between two markers (begin and end), not a single marker line, so the
  test can recompute it from the document itself.
