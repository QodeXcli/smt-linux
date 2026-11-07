# Head controller: the F3U48 clone PLC

**DECIDED 2026-11-01. NOT FITTED. NOT POWERED.** Nothing in this document moves or powers
anything. Every physical step is for the owner, at a bench, and a hand on the E-stop does not
by itself protect the head: what the E-stop removes on the head is unrecorded (gate G0).

This is the working document. The evidence record is `docs/HARDWARE-FINDINGS.md` §23, and the
safety entry that came before both is `docs/SAFETY-RESIDUALS.md` (2026-11-01). Evidence that
arrived later on 2026-11-02 is in HARDWARE-FINDINGS §24 (a third-party V8.8 tree) and §25 (the
maker's manual, a factory diagram and chat answers), logged first in SAFETY-RESIDUALS (heading
lines 5100, 5141 and 5209).

**Update 2026-11-02 (DOC and CHAT evidence arrived; nothing measured, nothing decided).** The
maker's 117-page F3U manual, a factory board diagram with the per-channel register bases, a
factory register table and short seller chat answers reached the owner. They change what is
**documented** (the channel scheme, the register layout, the rates, the instruction list, the
Ethernet defaults, the retention class) and change **nothing that was measured**, because nobody
has measured anything on this PLC. **No gate passes and the verdict is unchanged: NO-GO for
fitting.** The update lives in: 1.3 (gates re-read), 6.1 (rules R6 to R8), 8.1 to 8.3 (what was
answered, follow-up questions 27 to 39, and the first reply to 27, 32 and 36), and 10 (evidence rows, first contact, the stage
plan). Older statements in this file that the documents overtook are corrected where they stand
and marked "updated 2026-11-02".

**Update 2026-11-02, later still (a best-estimate bench build; nothing measured, nothing decided).**
On the owner's instruction the whole program was written with each unknown at its closest estimate,
in a separate file and a separate build, so that the bench tests show which estimates hold. The
canonical pin table still refuses, **no gate passes, and the verdict is unchanged: NO-GO for fitting.**
Section 11 is the working view; the record is `docs/HARDWARE-FINDINGS.md` §25.15, logged first in
`docs/SAFETY-RESIDUALS.md` (heading line 5252).

**Update 2026-11-02, review (software only; nothing measured, nothing decided).** A review of the
best-estimate build found miscounts and a citation that did not hold, a defect in module B (a
channel still busy after an abort could be taken for the next move's start, now refused as reason
4) and a conflict with rule R8 on channels Y4 and Y6 (moves on axes 4 and 6 are now refused by the
bench driver). The corrections stand where they apply, in 10.5 and 11.1 to 11.5, each marked as
coming from the review, and are logged in `docs/SAFETY-RESIDUALS.md` (entry headed "2026-11-02
(review, software only, nothing fitted)"). **No gate passes and the verdict is unchanged: NO-GO for
fitting.**

**Update 2026-11-02, design (software only; nothing fitted, nothing measured).** The head backend
selection and head-PLC host integration design is recorded in `docs/HEAD-BACKEND.md`, logged first in
`docs/SAFETY-RESIDUALS.md` (entry headed "2026-11-02 (design, software only, nothing fitted)", called
"the 2026-11-02 design entry" below). Where the design departs from this file, the older text is
marked where it stands and an amendment dated "2026-11-02 (design)" gives the reason: 1.3 (notes
under G5 and G7), 4.4 (one note), 4.5 to 4.8, 9.2 (one mark), 9.3 (item 10) and 10.5. Section 12 is the pointer. **No gate passes
and the verdict is unchanged: NO-GO for fitting.**

**Tags.** CONFIRMED (source named), INFERRED (reasoned, must be checked), GUESS (no evidence
either way), UNKNOWN (nobody has the fact), SELLER (marketing text, not a measurement), SEEN (in
the owner's photo, a phone screenshot of about 6 px/mm), DOC (a primary document that was
opened), PRECEDENT (another clone family, **not this board**).

**DOC and CHAT as used from 2026-11-02.** In every row marked 2026-11-02 and in section 10,
**DOC** means a document the owner received for this PLC and states is the maker's and exact for
his board (the F3U manual, the factory board diagram, the factory register table, the factory
photos), and **CHAT** means a one-line answer from the seller shop in a chat. The DOC of the
section 4.1 "real Mitsubishi family" column keeps its older meaning, and `DOC (V8.8)` belongs to
the V8.8 package only (§24). **Neither DOC nor CHAT is MEASURED, and nothing about this PLC has
been measured by anyone.** Manual page numbers are PDF page indices. **UNATTRIBUTED** means a text the owner pasted without saying who wrote it (§8.3): neither CHAT, DOC nor MEASURED.

**What has and has not been run.** No GX Works2 exists in the authoring environment, so no
ladder was compiled or run on any PLC. There is no PowerShell there either, so no PowerShell
was run. Python tools and mocks are written for **local loopback only**; a mock says nothing
about the real board. Nothing was ever sent to real hardware.

**Why this board at all.** The factory head board (`192.168.2.116:2000`: twelve Z lifts, twelve
rotations, 24 valves) died on 2026-10-29, cause unknown, firmware never backed up. What the head
carries now: 8 vacuum valve coils (H103-DM, 24 V), 8 Z steppers, 8 R steppers, Z home sensors.
On 2026-11-01 the owner bought a listing titled "仿三菱16轴PLC" (imitation of Mitsubishi), 44 in,
28 out, Ethernet, GX Works2, and asked for its program to be written too so the project is not
stalled.

---

## 1. Verdict and gates

### 1.1 Verdict

- **Bench evaluation of the board alone, nothing connected to the machine: proceed.** Use a
  separate laptop, not the machine PC. Price and return terms are unknown, so ask first
  (seller question 15). Do not call it "cheap and reversible" until they are known.
- **Fit to the head (drivers, valves, sensors, machine): NO-GO today.** Passing G0 to G8 below
  only permits *supervised first-motion commissioning*. It is not a clearance and not a safety
  approval.
- **By count it fits.** 16 axes cover 8 Z + 8 R with zero spare. 8 vacuum coils, 8 Z home inputs
  and one lamp fit in the labelled I/O.
- **Pulse frequency is not binding at the host's assumed speeds.** Z is about 1.0 kpps and R
  about 5.9 kpps, and both host timings are labelled "assumed". The project goal is the maximum
  speed the mechanics can deliver (`CLAUDE.md`), so at target speeds these decide it: the real
  cap (per axis or total), concurrency, ramps, and the old drivers' input bandwidth. None is
  documented. *(Updated 2026-11-02: CHAT gives 300 kHz for the first 8 axes and 200 kHz for the
  last 8, and the frequency operands of ZRN, DRVI, DRVA and DVIT stop at 200,000 Hz (PLSV takes a
  wider range, p.58), so the planning ceiling is **200 kHz per axis**, this repository's own choice
  and not a limit the board is documented to enforce. The total rate, 16-axis concurrency, the ramps and the old drivers'
  bandwidth are still undocumented or unmeasured; HARDWARE-FINDINGS §25.5.)*
- **What decides it is only partly documented (updated 2026-11-02).** The maker's manual, a
  factory diagram and chat answers now give the instruction list, the pulse and direction scheme
  (Y0 to Y17 with Y20 to Y37), the per-channel registers, the Ethernet defaults and the retention
  class (HARDWARE-FINDINGS §25; all DOC or CHAT, none measured). Still undocumented or
  unmeasured: the maker's name, the header pin order and level, the output state at STOP,
  power-up, fault and Ethernet loss, scan time and watchdog, retentive write behaviour, and any
  proof that 16 axes run together with independent ramps and exact counts (§25.11). What the
  paragraph said before ("no manual, maker name, pulse-header pinout or instruction list") is
  retired for the manual and the instruction list and stands for the maker name and the pinout.
- **The PLC acknowledges nothing by itself.** Ack, done, heartbeat and watchdog have to be
  written by us in ladder, on an undocumented engine. Estimate 42 to 77 working days (GUESS),
  more than half of it depending on the clone (section 4.9).
- **Opaque firmware again.** The owner rejected the factory board because its firmware was
  opaque and buggy. This clone is equally opaque, and its maker is still not named (the manual
  says "our company"; the chat names only the seller shop). The manual documents the
  instructions, not the firmware.
- **If the seller cannot supply a manual that names the pulse instructions and the header
  pinout, treat the PLC as NO-GO for the head.** Guessing a 16-axis engine through GX Works2 is
  not a plan. *(Status 2026-11-02: a manual that names the pulse instructions arrived; the header
  pinout did not. The documents give only the label order `DIR+ DIR- PUL- PUL+` and "no 24 V",
  with no physical pin order or level, so this condition is **not discharged**. Follow-up
  question 27.)* Earlier fallback research is in
  `/mnt/project-files/head-board-burn/head-controller-selection-fa.md` (2026-10-29: a TMCM-6110
  option that answers every command with a status). It was **not re-verified** here. Its ZMC416BE
  route was already rejected by the owner (heavy, about 64 motor wires).
- **The PLC does not meet the owner's recorded wish** (2026-10-29) for 4-wire motors screwed
  under the controller's terminals with drivers built in. It emits PUL/DIR only. Sixteen
  external drivers, their supplies and their cables are still needed (section 3).

### 1.2 Gates before the PLC touches the machine

The wording of G0 to G8 is unchanged by the 2026-11-02 evidence. Section 1.3 re-reads each against
it. **No gate is passed.**

- **G0 (before ANY head motor is connected).** (a) What the E-stop removes on the head is measured: driver supply, valve supply, pump, a held part. (b) With everything unpowered, each Z carriage is pushed by hand: does it hold or fall? (c) A reachable independent isolator sits on the head driver supply during commissioning. This is a bench aid, not a safety function.
- **G1.** Burn cause found, or every old-chain part in the head path is treated as untrusted and replaced. That set includes the old drivers, wiring and supply, and also the new SAMSR motors, their cables and connectors. The motor swap is the only change reported before the failure.
- **G2.** Pulse-header voltage and pinout measured and compatible with the driver's input stage.
- **G3.** A per-line target state is defined first, from hamed's hold-or-drop vacuum decision and each driver's enable polarity. Then output states are measured at RUN to STOP, power-up, CPU or watchdog fault, and Ethernet loss. "All off" is NOT automatically the target (see section 3.6).
- **G4.** Concurrent axes with exact counts and independent ramps proven, at the rates needed now and at the speeds the project wants.
- **G5.** A working Ethernet protocol with at least 3 simultaneous host connections (main, stop door, link worker), plus GX Works2 occupying a slot while commissioning. Two of the documented clone behaviours fail this: the 2-channel Modbus class and the one-connection-per-port MC class.
- **G6.** The ack, heartbeat and watchdog ladder is proven on the bench. The decision on blocking versus queued writes is made (section 4.5; **made 2026-11-02 12:10 UTC: queued**). The stop path is shown not to block.
- **G7.** Docs-first entries are written BEFORE any hardware change, including a replacement in Part A, and the stop and E-stop arrangement is decided.
- **G8.** First-motion conditions: axis uncoupled or nozzle clear of board and feeders, low current, slow speed, homing direction and sensor polarity proven on that axis. No controller-enforced travel limit exists; the 42 mm Z limit is host-only.

**Note to G1, 2026-11-06 (evidence): the supply is measured before any new board is powered from it (rule R9, 6.1).**
hamed reported on 2026-11-05 that the supply's input displays 36 V for a 24 V setting and 18 V for a 12 V setting,
both exactly 1.5 times the setting. That is REPORTED and UNMEASURED: the display or the supply may be what is
faulty. It is a **lead** for the burn and not a finding, and the earlier lead (a failing driver putting 24 V on the
PUL/DIR lines that the old board's buffers drive directly, 3.2) is not refuted. G1's wording is unchanged and the
supply is already in its set of untrusted old-chain parts. What is added is a check that comes before ANY new board
(the PLC, a driver board) is powered from the machine's supply:
- Measure the supply's output with a multimeter, under no load, and record the value, the supply's label (model and
  rated output) and the date. The supply's display is not a measurement.
- Check every other board on that supply against the measured value, from the board's own label and silk: the Z
  driver board (reported to have 25 V capacitors), the valves (24 VDC), and the 4-channel R driver board whose silk
  reads VM 6 to 28 V (REPORTED; hamed's message calls it "Y74", which is not the PLC output Y74 of the Y70-Y75 plug). Connect
  no board whose limit is below the measured value. A real 36 V supply would destroy the 4-channel R driver board.
- The PLC's pulse and direction interface should be galvanically isolated (opto) from the driver side (3.2).

Recording a value passes no gate. `docs/SAFETY-RESIDUALS.md` (2026-11-06, head board burn) has the entry, and bench
card A2 (`head-plc/bench/BENCH-FA.md`) carries the steps.

**Note to G1, 2026-11-06 (evidence, second): the old board's 24 V main current path burned, was connected again and burned again (rule R10, 6.1).**
hamed reported on 2026-11-06 that he found the cause: the newly installed stepper motors apparently needed more
current; the driver board has no problem; a wire on the controller board, seen from the back, was burned; he
connected it again (his word is "wasl-esh kardam", I connected it; "bridged" is this project's reading, and how, and
with what, is unknown) and after the reset it burned again. Asked which pin or connector the burned path reaches
(24 V, 5 V or a motor wire), he answered "24 V main current". That is REPORTED. No photo of the burned place has been
seen (no evidence), nothing is measured, whether it is a printed trace or a loose wire is unknown, and so are what
"the reset" was and whether the second burn is at the same place. It qualifies the earlier "no burn marks" report,
which rested on a view of the front of the board: the burn he now reports is visible only from the back. It is a
**lead** for the burn and not a finding. It is the newest report and better evidenced than the display figure above
(an observation on the board, not a display); that ranks the kind of evidence only. It does not close the
supply-display lead, which stays open and unmeasured, it does not replace the hypothesis of 3.2 (a failing driver on
the PUL/DIR lines), which names a mechanism, and it does not refute it: an overvoltage could have shorted a part, and
a shorted part would burn the same path again after a repair. A burn that repeats after a repair points to a fault on
the load side that is still there, or to a path or a repair that cannot carry the load (INFERRED). G1's wording is
unchanged and the old chain stays untrusted, including everything that may lie downstream of that path (the Z drivers
fed through the header, INFERRED from labels and a photo; whether the R drivers and the valves were fed the same way
is not known). What is added:
- The old board is not powered again, and the burned place is not connected or bridged again. No fuse has been seen on
  its 24 V input (photo of the front only; the back was never seen), so no fuse is known to protect that path. If a
  repair is stronger than the part that burned, it removes the weakest point of the path (INFERRED).
- The 24 V main current does not pass through the PLC board or any board that only carries signals. Each branch (Z
  drivers, R drivers, valves) is fed from the supply directly, with its own fuse (R10).
- Before a branch is powered for the first time: with the branch disconnected from the supply and from the other
  branches, the supply unplugged from the mains and the capacitors discharged, the resistance between its 24 V and GND
  at its input is read at time zero and after 5 s, and recorded (bench card A2 step 8, row A-02f). Suggested criteria
  (engineering judgement, as in 6.2 and cards A4 and A7): steady below 10 ohm after 5 s is a short, and the branch is
  not powered; between 10 and 100 ohm is unclear, the number is recorded and the branch is not powered until the project
  answers. Only the short criterion is set; the expected resistance of these boards is not known. A normal reading is
  not permission to power a branch and does not make an old-chain part trusted (G1). The old head board's own reading
  is row A-11 (card A4), not A-02f.

Recording a value passes no gate. `docs/SAFETY-RESIDUALS.md` (2026-11-06, head board burn: the burned 24 V main
trace; "trace" is the project's word, his is "wire") has the entry and its corrections, and bench card A2 (step 8, row
A-02f) carries the measurement.

### 1.3 Gates and rules re-read against the 2026-11-02 evidence (added 2026-11-02): no gate passes

Every gate asks for a measurement, a decision or a proof on this board. The new evidence is DOC
and CHAT (what a document or a seller says) and nobody has measured anything, so **each gate stays
NOT PASSED**. The column "What it adds" is what a reader gets to check; the column "What does not
change" is why that is not a pass. Sources: HARDWARE-FINDINGS §25; SAFETY-RESIDUALS (2026-11-02,
heading at line 5141).

| Gate | What it adds (DOC or CHAT) | What does not change | Status |
|---|---|---|---|
| **G0** E-stop reach, Z fall, isolator | Nothing. No page and no chat line touches the E-stop, the head supply, a carriage falling or a held part. | All three parts are still the owner's measurements. | NOT PASSED |
| **G1** burn cause, or old chain untrusted | Nothing. No page touches the burn. | The old drivers, wiring, supply, motors, cables and connectors stay untrusted unless a measured fault is fixed. | NOT PASSED |
| *Note to G1, 2026-11-06 (evidence)* | One REPORTED, UNMEASURED lead: the supply's display shows 36 V for a 24 V setting and 18 V for 12 V (exactly 1.5 times); the old board's LED went off after about an hour of correct rotation with the new motors; no burn marks. The converter on the old board is INFERRED to be a TPS54331 from the silk "54331" (30 V absolute maximum as supplied, not re-read here), and all its electrolytics are 25 V. | Nobody has measured the supply, and the display or the supply may be what is faulty. The burn cause is not found, the earlier lead (a failing driver on the PUL/DIR lines) is not refuted, and the old chain stays untrusted. The pre-power check (1.2, R9) is a measurement the owner makes; a recorded value passes nothing. | NOT PASSED |
| *Note to G1, 2026-11-06 (evidence, second)* | One REPORTED lead, the newest: hamed says the old board's "24 V main current" path (a wire seen from the back of the controller board) burned, was connected again and burned again after the reset, and that the new motors apparently needed more current. No photo, no measurement. It qualifies "no burn marks", which rested on a view of the front. | A repeat burn after a repair points to a fault on the load side that is still there, or to a path or a repair that cannot carry the load (INFERRED). The cause is not found, the supply-display lead and the failing-driver lead are not refuted, none is ranked above another, and the old chain stays untrusted. R10 (24 V main current not through the PLC board, fused branches) and the power-off resistance of each branch are requirements and measurements for the owner; a recorded value passes nothing. | NOT PASSED |
| **G2** header voltage and pinout measured and compatible | A claim to confirm: each plug is labelled `DIR+ DIR- PUL- PUL+`, the output is "differential", and the factory says "do not connect 24 V" (§25.9). The 16 pulse and direction pairs are named (§25.2). | No physical pin order, orientation, level, drive current or minimum pulse width is given, and nothing is measured. The old drivers' input stage is still unidentified (§9.3 item 1). A documented "differential" is not a compatibility result, and the rule against 24 V on a header pin stands. | NOT PASSED |
| **G3** target state defined by the owner, then outputs measured at transitions | One chat line, "same as Mitsubishi" (CHAT, about 05:32 UTC), which names no state and no group. The manual is silent (a text search found no power-up statement, no "all outputs off" flag and no cable-loss text). A RUN/STOP slide switch is on the board and is now a thing to test. | The target state is still the owner's hold-or-drop decision. The chat line is not a number and is not a pass for any line. The parts of the question about an all-outputs-disabled flag and the time to the first scan got no answer. **Added later on 2026-11-02:** an UNATTRIBUTED text (about 10:18 UTC, §8.3) says the general outputs "hold" at STOP and after a pulled cable, which is the opposite of the lead's OFF reading of the chat line for `Y40` and up; if a communication stop leaves the PLC in STOP it conflicts with itself (the question asked it as a separate event), and it is not a number either. T3 carries both claims. | NOT PASSED |
| **G4** concurrent axes, exact counts, independent ramps, at the needed and the target rates | Per-channel speed and ramp registers (DOC for Y0 to Y7; the Y10 to Y17 layout is INFERRED), CHAT per-axis rates (300 kHz for the first 8, 200 kHz for the last 8), instruction operand limits. Planning ceiling: 200 kHz per axis. | No concurrency, exact count, stop behaviour or independence is shown. Any total or CPU-load limit is unanswered. Whether the instructions accept Y10 to Y17 is not documented (footnotes name Y0 to Y7). PLSY and PLSR operands are not described. | NOT PASSED |
| **G5** a working protocol with at least 3 host connections plus GX Works2 | A documented socket model: 8 sockets, the same IP and port count as one connection, frames handled once per scan, sockets 0 to 3 closed and 4 to 7 open at the factory, Modbus TCP only as socket mode 3 (§25.8). | No connection was ever opened to the board. The Modbus TCP port is not stated. The number of simultaneous host connections, and whether GX Works2 takes a slot, are unmeasured. Documented unauthenticated writes and default-open sockets make the exposure larger (rule R8). | NOT PASSED |
| *Note to G5, 2026-11-02 (design)* | The host design (`docs/HEAD-BACKEND.md` §2.1; the 2026-11-02 design entry) names the three host connections #1 `main`, #2 `hb` and #3 `stop`, with the 8081 door sharing #3, instead of main, stop door and link worker (4.7, amendment). | The count is unchanged: three host connections, plus GX Works2 in a fourth slot while commissioning. The gate's wording is unchanged, and no connection was ever opened to the board. | NOT PASSED |
| **G6** ack, heartbeat and watchdog ladder proven; blocking or queued decided; stop path not blocking | Named hazards the ladder must handle: M8029 does not operate on a mid-move abort, BUSY OFF does not mean stopped, an in-RUN edit decelerates the axis, limit flags are program bits, no cyclic writes to retentive registers (R7). | Nothing is proven on the bench, and `head_v0` writes words every scan in ranges that may be retentive (open item, 10.5). The blocking-or-queued decision (4.5) was made by the owner on 2026-11-02 at 12:10 UTC (queued); that meets one clause of G6, not the gate. | NOT PASSED |
| **G7** docs-first before any hardware change; stop and E-stop arrangement decided | Nothing. This update changes no hardware, so no hardware docs-first entry is due by it. | The stop and E-stop arrangement for the head is still the owner's undecided choice (3.7). | NOT PASSED |
| *Note to G7, 2026-11-02 (design)* | The host design implements one stop and E-stop arrangement for the head, in software only (`docs/HEAD-BACKEND.md` §6 and §7.3; the 2026-11-02 design entry). | That arrangement is the software half of the stop and E-stop arrangement, decision 16 of `docs/HEAD-BACKEND.md` §12, and it stays open and hamed's: writing it decides nothing. The design changes no hardware. The hardware arrangement of 3.7 stays undecided; decision 16 does not cover it, and accepting 16 alone does not meet G7's second clause. | NOT PASSED |
| **G8** first-motion conditions | The homing and jog hazards of the instructions: ZRN stops from creep without deceleration, a DOG on any input other than X0, X1, X4 or X5 is scan dependent, DSZR cases 3 and 4 run onto a limit switch, PLSV sign change, DVIT rules (§25.7). Limit flags are M bits and no page says a physical input feeds them (INFERRED from the silence). | No controller-enforced travel limit exists. A ladder that copies a sensor into a limit flag is an interlock inside an uncertified device, not a limit. The 42 mm Z limit stays host-only. Homing direction and sensor polarity are unproven on every axis. | NOT PASSED |

**Rules R1 to R5 (6.1), re-read.** R1 (no connection to the old head wiring, supply or drivers
before Part A) is unchanged: the documents say nothing about the burn. R2 (power off and
discharged before touching a wire) is unchanged. R3 (ESD strap; no megger or hi-pot) is unchanged.
R4 (nothing from the seller on the machine PC) stands and now has a concrete case: the chat mentions
"U-disk generating software" for the USB-A port (not supplied; if it comes, it is seller software and
unvetted), and the manual names GXWork2 or GX Developer 8.86 with its download addresses missing
(p.11). None of these is installed on the machine PC. R5 (docs-first before a replacement
or wiring) is unchanged and is the reason this update was logged before it was written. New rules
R6 to R8 are in 6.1.

---

## 2. How it fits the head

| Item | Verdict | Basis |
|---|---|---|
| 8 Z + 8 R pulse axes | FITS by count, zero spare | 16 headers (SEEN); 16 pulse channels Y0 to Y17 with directions Y20 to Y37 (DOC, updated 2026-11-02, HARDWARE-FINDINGS §25.2). Heads 9 to 12 would need 24 axes and are not needed: the machine is an 8-head machine (`docs/HARDWARE-FINDINGS.md:195`), and `xzsj.txt` has 12 rows with heads 1-8 populated and 9-12 reserved. |
| Pulse rate | Not binding at assumed speeds | See 2.1. |
| Pulse rate at target speeds | UNKNOWN beyond a 200 kHz per-axis planning ceiling (CHAT and DOC, updated 2026-11-02) | See 2.1. The old drivers' input bandwidth may limit first. |
| Concurrency | UNKNOWN | Today's cycle moves one nozzle at a time (`docs/CYCLE.md:1041`), so about 2 to 3 moving head axes. A multi-nozzle burst pick, deferred by the repo until after the first real pick run, would need up to 8 Z at once. Size by the project goal, not by today's cycle. Updated 2026-11-02: no document or chat line says that 16 axes run together; the seller was asked and did not answer that part (8.1). |
| Ramps, speed and accel units | UNKNOWN | The old board took 8 `p` frames whose units were never established (`webui-server.ps1:1969`). Updated 2026-11-02: the factory table gives each channel a base speed, maximum speed, creep and origin-return speeds and **acceleration and deceleration times in milliseconds** (DOC, Y0 to Y7; HARDWARE-FINDINGS §25.3). The contract's ACCEL is in pulses/s^2 (`head-plc/INTERFACE.md` section 1, item 6), so a conversion is needed, its meaning (time from which speed to which) is not stated, and the generator's null table accepts only the pulses/s^2 unit (10.5). |
| 8 vacuum coils | FITS by count | H103-DM (the label reads H103-DM; `CLAUDE.md` writes H1O3-DM): 24 V, 1.2 W, 3/2 NC, 100%ED (CONFIRMED, `docs/HARDWARE-FINDINGS.md:56`). 1.2 W / 24 V = 50 mA each, 0.4 A total (arithmetic). Per-point and per-group rating of the clone UNKNOWN. |
| Blow / purge | OPEN | The owner confirmed 8 coils. The burn report says only suction 1-8 was wired. The host refuses blow (`blow_polarity_unproven`, `webui-server.ps1:5312`, `docs/SAFETY-RESIDUALS.md:4730`, step 20 item 6). Which valve a purge would use on an 8-coil head is unrecorded. An earlier "8 blow coils, 33 outputs" scenario is **withdrawn**. |
| Output budget | FITS, if PUL/DIR are separate points | 8 vacuum + 1 lamp + 16 optional enables is at most 25 of 28-30. Enable lines are optional (section 3.3). Updated 2026-11-02: the diagram puts the 16 pulse points at Y0 to Y17 and the 16 directions at Y20 to Y37, apart from the general outputs Y40 and up (DOC; seller question 5 got no chat answer). The general outputs are 30 on the silk (Y40 to Y75) and 32 on the diagram (Y40 to Y77); the two the silk lacks are not identified. |
| Home inputs | FITS by count | 8 of 44-48. The old board had 12 home inputs with 9 wired (burn report, photo-based; `docs/HARDWARE-FINDINGS.md:33`) and a 5V/GND header. Nozzle 2 did not report home on 2026-10-18. The clone's input voltage and type are UNKNOWN (FX3U-style 24 V is an assumption only). Updated 2026-11-02: CHAT says NPN, and the diagram labels one COM terminal; the threshold, voltage, filter time and which COM wiring turns an input on are not stated, so no sensor is wired from the diagram's sketch. The manual's fast DOG inputs for ZRN are X0, X1, X4 and X5 only (pp.44, 45; generic text, not tied to this board), so at most four of eight Z home sensors could be on fast inputs and the rest would be scan dependent. |
| R home | None needed | R has no sensor. After any stop its position is recovered only by an operator SET_COUNT (`head-plc/INTERFACE.md` section 4.5). `UnverifiedRotationFeedback` stays an active residual (`docs/SAFETY-RESIDUALS.md:123`). |
| Z feedback | None | Open loop. A pulse counter is the commanded position, not a measured height. Z height stays a belief. |
| Vacuum feedback | None today | The host states "nothing senses the vacuum" (`webui-server.ps1:7231`). The "4AD" silk and the fitted AD INPUT connector are a GUESS at an option, with ranges and any sensor unknown. Updated 2026-11-02: the diagram lists an AD-IN block (`A0 A1 0V 5V`, registers `D8030` and `D8031`, two channels against the silk's "4AD"); ranges and any sensor stay unknown and the head design does not use it. |
| Valves at STOP or power loss | UNKNOWN | 3/2 NC: de-energised vents, so a held part drops (INFERRED, no datasheet). The repo stop policy is to leave vacuum as it is (`webui-server.ps1:8444-8451`). Updated 2026-11-02: one chat line, "same as Mitsubishi", names no state (1.3, G3); a later UNATTRIBUTED text says the general outputs hold at STOP (8.3), which would leave a held valve held (hold or drop stays the owner's decision); the unsafe part would be a held output wired as a driver enable. |

### 2.1 Pulse rate arithmetic

| Quantity | Arithmetic | Result | Status |
|---|---|---|---|
| Z at the host's assumed speed (100 ms/mm = 10 mm/s) | 100 pulses/mm x 10 mm/s | 1,000 pps = **1.0 kpps** | 100 pulses/mm was measured on the **old head chain only** (1000 steps = 10 mm, 2026-10-18, `docs/SAFETY-RESIDUALS.md:1766`; `CLAUDE.md:407` still says unchecked) and is unmeasured on any PLC chain; the speed is "assumed" (`webui-server.ps1:3053`, `ms_per_mm = 100.0`, `source = 'assumed'`) |
| R at the host's assumed speed (3 ms/deg = 333 deg/s) | 17.778 pulses/deg x 333 deg/s | about 5,920 pps = **5.9 kpps** | the 17.778 is `r_steps_per_deg` (`cycle.ps1:1130`), carried over and never measured on this machine (`docs/SAFETY-RESIDUALS.md:3568`), and the R motors were swapped; the speed is "assumed" (`webui-server.ps1:3516`, `ms_per_deg = 3.0`, `source = 'assumed'`) |
| "400K" read as a total over 16 axes | 400 kpps / 16 | **25 kpps** each | UNKNOWN whether "400K" is per axis or total. Updated 2026-11-02: CHAT gives per-axis figures (300 kHz for the first 8 axes, 200 kHz for the last 8), so this reading is not the seller's statement; any total or CPU-load limit stayed unanswered |
| Every axis at the planning ceiling (scenario) | 16 x 200 kpps | **3,200 kpps** | arithmetic on the DOC and CHAT ceiling (HARDWARE-FINDINGS §25.5); whether the engine can run it is UNKNOWN |
| R at 3 rev/s (scenario) | 17.778 x (3 x 360 = 1,080 deg/s) | **19.2 kpps** | GUESS, not a repo value |
| Z at 250 mm/s (scenario) | 100 x 250 | **25 kpps** | GUESS, not a repo value |
| All 16 axes flat out (scenario) | 8 x 14 kpps (Z) + 8 x 8.8 kpps (R) | **182.4 kpps**, 46% of a 400 kpps total, 73% of the 250 kpps aggregate cap seen in another family | GUESS, PRECEDENT for the cap |
| Old driver input stage, if PC817-class optos | 4 us typical, 18 us worst-case rise and fall | roughly **10-25 kHz**: the driver limits first | UNKNOWN which driver |

### 2.2 What the old board did that must now be authored on the PLC

- The boot announcement `OK`, and the reset and Z-home sequence (`101w`). The vendor sequence
  also moved nozzle 4 down, up and round three times on 2026-10-18. That is not understood.
- Parameter handling in units never established. The board stored a Z reset group (`51/52/53p`)
  that the host deliberately never sends, because uploading it moved nozzles more than 15 mm on
  2026-09-12. `CLAUDE.md:453` says the head board "must genuinely persist" its parameters. That
  stored copy died with the board. Whatever homes Z now must be authored and bench-measured.
- Move completion (today the host's "done" is a timed belief), STOP semantics, and the head's
  own restart signal (`head_rebooted`, `cycle.ps1:1588`).

---

## 3. Wiring

**Nothing below is verified for this board. Do not wire by cable colour.**

### 3.1 Power

- Probably 24 V at the `0V 24V 24V` terminals beside POWER (INFERRED). Those terminals share
  the OUT4 plug with Y70-Y75 and may be a load supply rather than the board input. Updated
  2026-11-02: the diagram's inset draws 0 V and +24 V wired to these terminals and the same rails
  feeding the valve coils (DOC); the supply range, current, isolation and fuse are not stated
  (HARDWARE-FINDINGS §25.9).
- No fuse or TVS identified. Three unmarked SMA/SMB-size parts and an empty 2-pad footprint
  beside POWER cannot be excluded. Two buck-style stages and no transformer are visible, so
  logic is probably not isolated from 24 V (INFERRED).
- Capacitors: three read about 6.3 V, one probably 35 V, four (two blue-top, two large black)
  are not legible. The burned board had five 100 uF 25 V capacitors on a 24 V rail. **Any
  capacitor on the new board's 24 V path must read 35 V or more before first power.**
- Put the drivers on a separate fused branch, and the valves on another. Measure the head supply
  first (Part A).
- ⚠ **The voltage of the machine's supply is unknown until a multimeter has read it (added 2026-11-06).** hamed
  reports (REPORTED, UNMEASURED) that the supply displays 1.5 times its setting: 36 V for 24 V and 18 V for 12 V.
  Until a reading is recorded with the supply's label and the date (rule R9, bench card A2), no new board is powered
  from it, and nothing here assumes the rail is 24 V. A real 36 V would be above the 25 V capacitors of the old
  board and above the silk limit of the 4-channel R driver board (VM 6 to 28 V, REPORTED), which it would destroy.
  The new board's own input range is not stated (above).
- ⚠ **The 24 V main current does not go through this board (added 2026-11-06).** The old board is INFERRED (from
  labels and a photo, 1.2) to have carried the Z drivers' 24 V through its own header and copper; whether the R drivers
  and the valves were fed the same way is not known. No fuse has been seen on its 24 V input (photo of the front only),
  and hamed reports that the main 24 V path burned, was connected again and burned again (1.2). This board's input
  range, current rating and fuse are not stated (above), so it is not known to carry that current and nothing here
  assumes it does. The drivers and the valves are fed from the supply on their own fused branches, and this board takes
  a small branch of its own for logic (R10). Fuse sizes are not chosen: they need each driver's set current and the
  number and current of the valves, none of which has been given.

### 3.2 Pulse headers to the old drivers

- Level, pinout and buffer chips are not legible. If the four pins are PUL+/PUL-/DIR+/DIR- (the
  sibling listing says "5V differential"), pin-to-0V readings are meaningless: measure between
  candidate pairs. *Updated 2026-11-02 (DOC):* the maker's driver sketch labels each plug
  `DIR+ DIR- PUL- PUL+` and the factory says the port is high-speed differential and "do not
  connect 24 V"; the board-side sketch reads `+ Y(dir) Y(pulse) +`, for example `+ Y20 Y0 +`
  (`crop_pulse_headers_pairs.png`). The physical pin order and orientation on the plug, the
  signal level, the drive current, the minimum pulse width and what the two "+" pins are (a
  driven complement or a fixed rail) are **not given**, so the advice to measure between pairs,
  board alone, stands (T4). The board has no stepper drivers: sixteen external drivers with
  differential pulse and direction inputs are still needed.
- The old board's flat cable (FC-30P) carried Z1-Z12 signals next to 5V/GND/24V. A drive-path
  fault pushing 24 V back into the logic is the burn report's leading hypothesis (hypothesis
  only; photo of the front only). [Added 2026-11-06: "leading" names a mechanism. The burned-path lead in 1.2 is the newest report and is better
  evidenced than the display figure, but nothing is measured and none of these leads is ranked above another.]
- ⚠⚠ **Never put 24 V on a header pin.** No series resistor value is given until the old driver
  model and its input stage are identified. Reference values differ by maker: the Leadshine
  DM542E wants 1 kohm at 12 V and 2 kohm at 24 V, while the DM556 ships set for 24 V with
  selector S2 and needs no 2 kohm. A fixed rule can underdrive one driver or fail to protect
  another.
- 5 V budget: if a header 5 V pin feeds driver optos, 32 inputs at 7-16 mA is 224-512 mA from a
  rail of unknown rating. Ask the seller (question 3).
- **Isolation (added 2026-11-06).** The PLC's pulse and direction interface should be galvanically isolated (opto)
  from the driver side, so that a fault or an overvoltage on a driver cannot reach the PLC's pulse headers by the
  path of the burn report's leading hypothesis. This is a design requirement and not a measurement. The headers are
  documented as differential outputs (DOC) and the logic is probably not isolated from 24 V (INFERRED, 3.1), so
  isolation is not something the board is known to provide. How it is met (opto-isolated drivers, or an isolation
  stage between the headers and the drivers) is the owner's decision; nothing here chooses a part.
- **Burned 24 V main path (added 2026-11-06).** The old board's flat cable carried Z1-Z12 signals beside 5V/GND/24V,
  and the Z driver board is INFERRED (labels and a photo, not traced) to have taken its 24 V from the old board's
  header, so the 24 V of the Z drivers would have passed through the old board's copper. hamed reports that the main
  24 V path burned twice (1.2). In the new wiring the cable between the PLC and a driver board carries signals, and a
  driver's 24 V comes to the driver from the supply branch (R10). A fault in a power branch should then reach the PLC
  neither through its supply nor through its signal lines (isolation, above). This is a design requirement and not a
  measurement; the burn cause is not found.

### 3.3 Enable (only if an enable line is wanted)

- Nothing shows the old chain had enable wiring. The flat cable carried Z1-Z12 plus 5V/GND/24V
  only. The header pin functions are unread. Updated 2026-11-02: the four labels on a pulse plug
  include no enable line (DOC), so any enable would come from a general output (Y40 and up).
- On the Leadshine DM542E and DM556 drivers (their manuals, read by the research run; the old drivers on this machine are unidentified) an energised ENA disables the drive and an unconnected ENA
  means enabled. With a sink output a dead PLC then leaves motors enabled and holding. If ENA is
  unwired, only removing driver power disables the drive.
- Test each driver. Its behaviour is unknown.

### 3.4 Valve outputs

- NPN sink is probable (weak inference). Prove it with a diode test and a resistor load.
  *Updated 2026-11-02:* the diagram describes the general outputs as NPN open collector, "24V 3A",
  with each valve coil drawn between +24 V and the output, and CHAT says NPN (DOC, CHAT). Whether
  3 A is per point, per group or in total, and any flyback or short-circuit protection, are not
  stated, so the diode test, the 470 ohm test (T11) and the flyback diode below stand.
- Group commons: G0 is on OUT1 and G1 on OUT2. OUT3 has no labelled common. OUT4 carries 0V and
  24V next to the board's own power. G0/G1 are not Mitsubishi COM terminals. Establish by
  continuity which common each group returns to, and tie it to the valve-supply 0V. The
  diagram's C0 (before Y40) and C1 (after Y57) sit where the photo shows G0 and G1; that they are
  the same terminals is INFERRED from position only.
- Wiring if sink: coil + to the +24 V rail, coil - to Yxx.
- Fit a flyback diode at every coil (1N4007-class, cathode to the + side) and assume the outputs
  have no clamp. Fuse each group of at most 4. Time the valve release afterwards, because a
  plain diode lengthens it (GUESS).
- The old board's ULN2003-class clamp diodes only work if the COM pin is tied to the coil
  supply. That was never checked on the old board (burn report). Its chip identity is
  unconfirmed (report: probably ULN2003A; `docs/HARDWARE-FINDINGS.md:34`: ULN2803-class). If the
  clamp was absent, valve kick on the shared rail is a burn candidate (GUESS).

### 3.5 Inputs

- Sink or source depends on the S/S wiring, which is unknown. One unlabelled terminal at the
  left of block 1 is probably the common (GUESS). *Updated 2026-11-02:* the diagram labels a
  single COM terminal at the left of the input row (COM0), the sketch draws COM and two example
  switches on one bus labelled 0V without showing the current direction, and CHAT says "NPN input
  output". The input voltage, threshold and filter time are not stated, and whether all 48 inputs
  share the one COM is not stated. No sensor is wired from the sketch.
- Identify each home sensor as NPN or PNP and by supply voltage before choosing. Do not connect
  any 5 V sensor until the input threshold is measured.

### 3.6 Output state at STOP: the target is a decision, not "all off"

- The repo stop policy is that a stop does not drop a held part (`webui-server.ps1:8444-8451`),
  and the E-stop cuts motor power, not pneumatics (`docs/SAFETY-RESIDUALS.md:139-140`).
- On a sink output with energise-to-disable drivers, "all off" means enabled and holding, while
  all valves de-energised means every held part drops.
- **The owner decides hold-or-drop first** (and for how long). G3 tests against that decision.
  Output state at RUN to STOP, power-up, CPU or watchdog fault and Ethernet loss is UNKNOWN for
  this board. *Updated 2026-11-02:* the manual is silent on all of them and the only CHAT statement is
  one chat line, "same as Mitsubishi" (CHAT), which names no state, group or duration. It is a
  claim in a chat, not a measurement and not an answer to the question asked; the target state
  is still not defined by it. A later UNATTRIBUTED text (§8.3; HARDWARE-FINDINGS §25.14) gives per-event claims that conflict with the lead's OFF reading and may conflict with each other; none is a measurement.
- *Host side, 2026-11-03 (design, docs/HEAD-BACKEND.md §6.6; step S14, partial):* the host reads the policy from `plc.valve_policy_on_stop` in `head-backend.json` (absent means hold; only the strings `hold` and `drop` are valid) and refuses `drop`, in every PLC mode, unless `gates.G3` of `docs/HEAD-PLC-GATE.json` is the string `pass`. The committed gate says `open`, so nothing on this machine can run drop. That `pass` convention is the recommended option of decision 12 of `docs/HEAD-BACKEND.md` §12 and is not decided. The host's check after ARM (D118 read back against the configured policy) is written as a function; the arm sequence that would call it is not written. None of this defines the target state or measures an output: G3 stays open, and a policy that is configured is in force only after an ARM latches it.
- *Host side, 2026-11-04 (software, nothing fitted; step S14b, `docs/SAFETY-RESIDUALS.md` (2026-11-04 (software, nothing fitted) - step S14b)):* the arm sequence now exists, so the S14 note above is finished in place. `Invoke-HeadPlcArm` reads D118 back after ARM and refuses with `valve_policy_mismatch` on a difference (S11c). Under `drop` the Reset keeps no nozzle open and the host's held list is emptied once the VALVE_STATE readback reads 0; under `hold` nothing changes. `/api/status.head_plc.valve_policy` and a page line report the configured policy, whether it was read back, and a mismatch. A readback of 0 after a `hold` ARM is also what the ladder's default and an unwritten config give, so for `hold` the check is weak; it is recorded and not strengthened. `drop` is still refused unless `gates.G3` is the string `pass`, the committed gate says `open`, and none of this defines the target state or measures an output.

### 3.7 E-stop arrangement: one option for the owner, not the stop design

⚠⚠ **Not a design, not a safety function.** Needs a qualified electrical review and a docs-first
entry before anyone wires it (G7). Full discussion: `docs/HARDWARE-FINDINGS.md` §23.7.

- Baseline option: the existing E-stop contact in series with the coil of a contactor `K2` that
  cuts the driver supply. No PLC output in that path, PLC logic feed not cut, an auxiliary
  contact read by a PLC input. Use contacts rated for DC inductive switching, and allow for
  driver bulk-capacitor inrush on re-close.
- A contactor `K1` on the valve supply is a **separate owner decision**. It reverses the
  recorded property that the E-stop does not cut pneumatics and a held part stays held. It would
  drop parts on every E-stop.
- Cutting driver power drops holding torque. If Z is back-drivable it falls. Test that by hand
  first (G0).
- This rewires the machine's only protective device. A contactor can weld unmonitored, and the
  auxiliary-contact read is software.

---

## 4. Software link

### 4.1 Protocol options (a cell for THIS board is UNKNOWN unless a DOC or CHAT row says otherwise; nothing is measured)

| Option | This board | Same clone class (other products, PRECEDENT) | Real Mitsubishi FX3U family (DOC as extracted by a summarising fetch tool, not re-read) |
|---|---|---|---|
| Modbus TCP server | UNKNOWN (GUESS: likely) | Port 502, server only, **2 or 4 connections** by model. FC03 up to 125 registers. | Not part of FX3U-ENET. A separate -P502 module exists; no mapping table found (INFERRED). |
| MC protocol 1E (A-compatible), binary or ASCII | UNKNOWN | MC "1E" on ports 5551 and 6551; **1 connection per port** in one manual. | FX3U-ENET, -ENET-L, -ENET-ADP: "Subset of A compatible 1E frame". Max 32 words per command. Connections ENET 8, ENET-L 4 (the manual text does not say MELSOFT is inside them). 1E commands 13/14 are remote RUN/STOP. |
| MC 3E / SLMP | UNKNOWN (GUESS: unlikely) | No evidence. | Q/L/iQ families. The SLMP manual does not list FX3U. |
| GX Works2 over Ethernet | UNKNOWN | **Conflicting** in two manuals of the same maker. | A separate "MELSOFT connection", frame not documented in what was read. Shares the connection budget. |
| Vendor-private / "Ethernet BUS" | The silk says "Ethernet BUS" beside "RS485 BUS" and "CAN BUS". It may be the maker's expansion bus, not a server (GUESS). | n/a | n/a |
| Modbus TCP on port 5000 (one third-party tree, Chuanrenji FX3U-IE V8.8; `docs/HARDWARE-FINDINGS.md` §24) | UNKNOWN. The V8.8 image and pin map are REFUTED as this board's; whether the clone derives from that code is UNKNOWN, leaning no. A hypothesis to test, not a protocol to assume. | **V8.8 only** (SOURCE, DOC), one tree and not PRECEDENT of this board's class: server only, port 5000 (not 502), unit id 1 with any other unit dropped without a reply, Ethernet off until `D7000` bit 15 is set and the board is power-cycled, 8 sockets served one per loop pass, no keep-alive, no authentication, exception replies with a wrong length field, `D n` at holding address 4096 + n. Default IP 192.168.1.88. | n/a (not a Mitsubishi design) |
| GX Works2 over Ethernet, in the V8.8 tree | UNKNOWN. The role of the listing's USB-A and mini-DIN is UNKNOWN. | **V8.8 only** (SOURCE, a static finding that can miss things): no Ethernet program-write path; the FX programming protocol is on a serial port (`USART1`). | n/a |
| **The maker's own manual (added 2026-11-02; DOC, pp.108 to 113 and 82 to 83; UNTESTED)** | 10M/100M, 8 sockets, frames handled once per scan. Default IP 192.168.0.150, mask 255.255.255.0, router 192.168.0.1, in `R30100` to `R30105` (read/write; no IP instruction; when a new value takes effect is not stated). Sockets 0 to 3 ship closed. Sockets 4 and 5 ship open with the "programming-port protocol" on TCP 5556 and 5551, sockets 6 and 7 open as UDP on 5558 and 5559. **Modbus TCP exists only as socket mode 3 and its TCP port is not stated.** The Modbus table of p.83 is the serial one: Y0 to Y377 and D0 to D7999 are readable, and M8000 to M8511, D8000 to D8511 and Y0 to Y377 are **writable**, with no protection described. What the programming-port protocol permits (program transfer, device writes, remote RUN or STOP) is not stated. | Not a class row. That 5551 appears both in the class rows above and in this DOC is not evidence that the board speaks MC 1E: on this board 5551 is a documented default-open programming-port socket (HARDWARE-FINDINGS §25.12). | Not a Mitsubishi manual. It defers to "the original FX3U manual" for instruction detail. |

Default IP in the clone class is 192.168.1.18, set through D8470/D8471 (PRECEDENT). For this
board: **DOC says 192.168.0.150/24, set through `R30100` to `R30105`** (updated 2026-11-02,
untested). `D8470` and `D8471` are the base of the Y10 block in the factory table (a DOC base, an
INFERRED layout), so the PRECEDENT's IP registers coincide with a pulse channel's current value
here: they must never be written as an IP on this board.

The default IP in the V8.8 tree is 192.168.1.88 (V8.8 only; UNKNOWN for this board). **It lies
inside the gantry subnet 192.168.1.0/24**, where 192.168.1.116 is a live controller and
192.168.1.106 is the machine PC. If the seller, a capture or a probe result suggests that
default, pull the machine network cable and disable the adapter first, use a direct cable from the
bench laptop, and give the laptop a static address that is none of .116, .106 and .88.
`plc_probe`'s `MACHINE_ADDRESSES` refuses the machine's own addresses and does not hold .88,
because that may be this board's own address (`head-plc/tools/PROBE-README.md`).

*Updated 2026-11-02:* the DOC default, 192.168.0.150, is also inside a machine subnet: the ZMC is
at 192.168.0.11 and the machine PC has an address on that subnet (`MACHINE_ADDRESSES` holds .11
and .106). The same precautions apply: pull the machine network cable and disable the adapter
first, use a direct cable from the bench laptop, and give the laptop a static address on
192.168.0.0/24 that is none of .11, .106 and .150. `MACHINE_ADDRESSES` refuses .11 and .106 and
does not hold .150, because that may be this board's own address. The board's address and socket
words are changed only by the owner at the bench (R8).

### 4.2 Why Modbus TCP first and MC 1E as the fallback

Recommended order, **conditional on the seller proving it**: Modbus TCP, then MC 1E, 3E only if
proven. The reason is connection count (INFERRED from the class manuals):

- With MC on 5551 and 6551 at one connection each and GX Works2 taking 5551, the host gets one
  MC connection. The port-8081 stop door would have no socket.
- Modbus gives 2 to 4 in the class, and its limits are documented.
- Gate G5 asks for at least 3 host connections plus GX Works2. Two documented clone behaviours
  fail it: the 2-channel Modbus class and the one-connection-per-port MC class.
- *Updated 2026-11-02 (DOC, untested):* the maker's manual describes 8 sockets (the same IP and the
  same port count as one connection), Modbus TCP as a slave mode of a socket option word, and, as
  read, names no MC protocol. The class reasoning above is therefore about a different family; for this
  board the order "Modbus TCP, then whatever the seller proves" stands only because Modbus TCP is
  the one documented server mode. Sockets 0 to 3 ship closed, so a Modbus TCP slave needs an option
  word written first (value `H0003` for a TCP-server Modbus slave on socket 0 is INFERRED from the bit
  layout; question 36), and its TCP port is not stated. That four closed sockets could all be
  opened as Modbus slaves is INFERRED, untested, and says nothing about the port-8081 stop door
  or GX Works2; whether the default-open sockets 4 to 7 can be closed or reused is not stated.

### 4.3 First-contact rules

- A dedicated NIC and subnet, no router, every output and motor disconnected, and only commands
  whose semantics the seller's manual proves. "Read-only" is an intention on undocumented
  firmware, not a guarantee.
- Every candidate protocol offers unauthenticated remote write and (in 1E) remote RUN/STOP.
  **Keep the head NIC isolated permanently**, not only for first contact. Prove that a remote
  RUN does not energise outputs or pulses (test T9).
- **First contact is reads only, and an unidentified PLC gets no write.** One request at a time on
  each connection; at most 125 registers per read and 123 per write; no write of any kind (coil
  or register) is sent by this repo's tools or host to a PLC that has not been identified. Identified
  means the seller's written manual names the address and the function, or a bench card that is
  explicitly a write test says so. The GX Works2 program download and device writes that the bench
  cards use are another path, with the conditions of their own cards (T1 and later); this rule does
  not license them and they do not satisfy it. A reply with a wrong length field is logged as a possible quirk, not read as a link
  failure and not as proof of a family. Nothing from the seller, and nothing from the third-party
  firmware package of `docs/HARDWARE-FINDINGS.md` §24, is installed on the machine PC, flashed,
  run, or copied from, on any machine; that package's licence is UNKNOWN.
- **On a clone, block instructions, scan time and output state are measured, not trusted.**
  Before a ladder relies on a block instruction (block clear, block move, fill, 32-bit move), test
  it on the board with a distinguishable pattern and in the same instruction order as the real
  ladder. Measure scan time with a free-running counter in the ladder read between two
  timestamps, not by trusting a scan-time register. Measure output state at reset, STOP and link
  loss (questions 11 and 19). These come from reading one third-party tree (`docs/HARDWARE-FINDINGS.md`
  §24.3, V8.8 only); they are written as rules because they cost little on any clone, related to
  that code or not.
- The tool for first contact is `head-plc/tools/plc_probe.py`. Run it only on the bench laptop.
- *Added 2026-11-02, from the maker's manual (DOC):* four sockets are **open at the factory**, with
  protocols whose permissions are not stated (the programming-port protocol on TCP 5556 and 5551,
  UDP on 5558 and 5559). A connect to them is a first contact with something that may accept
  program writes or RUN and STOP. See section 10.3 for what that means for `discover` and for the
  first power-up.
- Byte layouts: the 3E layout and device codes (D=A8, M=90, X=9C, Y=9D) match the SLMP manual
  (SH-080956ENG), which covers Q/L/iQ-R, not FX3U. Only the request-data bodies of two manual
  examples match byte for byte; the header, length and write command bytes are
  builder-generated. **The 1E layout is reconstructed from text fragments, is UNVERIFIED**, and
  probably lacks a trailing fixed 00H after the points byte. The builder's own static checks
  are circular (they compare against hand-typed copies). Treat every 1E byte as unverified until
  checked against the Mitsubishi PDF.

### 4.4 Interface design (never run on any PLC; PROPOSAL only)

The register contract is `head-plc/INTERFACE.md`. Its properties:

- Single writer per word group, sequence number written last, a check word, ack and result
  registers, a heartbeat each way, a boot counter, a PLC-side host watchdog, and a latched STOP
  cleared only by an explicit reset.
- The ladder refuses motion and valve-on while stopped or not armed. This **narrows** the
  stale-frame window by at most one scan. It does not close it, because the main thread and the
  stop door use different connections with no ordering guarantee.
- The independent-worker heartbeat does not catch a hung request thread or cycle executor, for
  example a nozzle left down. Only the door or the E-stop does. *(For the host design, 2026-11-02: the heartbeat is leased from the server's main thread, so a main thread that is truly stuck stops the beat and is designed to trip the PLC watchdog, which is unproven until G6; an executor that keeps running but leaves a nozzle down is still not caught. See `docs/HEAD-BACKEND.md` §7.1.)*
- Retention is unknown (empty battery footprint). The latched STOP and boot counter must come up
  with STOP_LATCHED set (cause BOOT) on every boot. *Updated 2026-11-02 (DOC):* the manual says
  data and the program are kept in Flash with no battery (p.1), marks `D200` to `D7999` and
  `R0` to `R32767` retentive and calls `D0` to `D199` and `M0` to `M499` "supports retention",
  which is ambiguous; when values reach Flash, what happens at a power loss and the write
  endurance are not stated (HARDWARE-FINDINGS §25.10). **Rule R7: no retentive register is
  written cyclically until the bench shows which ranges are retentive and how they are written.**
  `head_v0` writes its heartbeat and sampled words every scan (10.5), so the contract still
  holds (it initialises every word on the first scan) but its cyclic writes are an open conflict
  with R7.
- ⚠ These are interlocks inside an uncertified device. They depend on the ladder, the scan, the
  pulse engine and the outputs all working. **They are not a safety function.**

### 4.5 Blocking versus queued writes: decided 2026-11-02 (queued), and it overturns "keep the return contract"

- Today `Send-Head-Udp` (`webui-server.ps1:813`) is fire-and-forget and costs microseconds. The
  stop core is ordered boards-first because the board frames cost about 2 ms
  (`webui-server.ps1:8432-8436`). The cycle executor is bounded to `step_budget_ms 5.0` and
  `max_ops_per_step 8` (`cycle.ps1:1130`).
- A synchronous PLC round trip (about 1 to 10 ms per request in the model, plus connect and
  receive timeouts on a dead or half-open PLC) would use the whole executor budget. In the stop
  core it would delay the gantry-board stop frames by (1 + open blows) x timeout.
- So writes go to a **link-worker queue**. Then `$true` can only mean "queued", not "left this
  PC". That weakens the `frame_not_sent` fault (`cycle.ps1:2409`), and acknowledgement faults
  (for example `head_rejected`, which does not exist in the code today) must be added.
- The stop path uses **pre-opened, non-blocking sockets with hard short timeouts**, so a dead
  PLC cannot delay the ZMC or gantry stop legs. Test T13 proves it.
- The Python reference link (`head-plc/host/plc_link.py`, tested only against the mock, never run on a PLC) states the rules a
  queued writer needs as H12, H14 and H15 of `head-plc/INTERFACE.md` section 4.8: a command issued before a stop is refused after it,
  an unconfirmed command is re-driven only within a bounded age and never after a stop, and the stop door reports a stop as
  acknowledged only on evidence (an acknowledged write, or `STOP_REQ_COUNT` moving). They are rules for a PowerShell port, not
  a proof that one works. *(For the host design, 2026-11-02: the rules run in `plc_link.py` itself, unchanged, inside a Python sidecar, and the stop leg is C#; see the added bullet below, which records where the host design departs from H12 and H15. "Never after a stop" above is shorthand for H14, whose own procedure re-drives a stale command once after a stop, under the stop latch, through `resolve_stale()`; see the H14 sub-bullet.)*
- Status: **DECIDED by the owner, 2026-11-02 12:10:25 UTC: queued writes through a link worker, the stop on its own
  pre-opened connection** (`docs/SAFETY-RESIDUALS.md`, entry "writes to the head PLC go through a queue", logged first).
  Until then this line read "DECISION REQUIRED, NOT MADE (gate G6)". The decision meets G6's "decided" clause only: the
  ladder proof on the bench and T13 (the stop path does not block) are still required, and G6 stays NOT PASSED.
- *Added 2026-11-02 (design).* **How the host design implements H12, H14 and H15** (`docs/HEAD-BACKEND.md`
  §2.1, §2.3, §2.4, §6.3 and §7.3; the 2026-11-02 design entry). Nothing of it is written yet beyond the documents. [Superseded in place by the step S7 status of `docs/HEAD-BACKEND.md` section 10: the stop leg is written (step S5) and wired under `plc-sim` and `plc-bench` (step S6), and step S7 writes the sidecar skeleton, with no PLC connection yet.]
  - **The queue and the link worker** are connection #1 of a Python sidecar, `head_link_service.py`, which the
    server starts. Every mailbox command (ARM, DISARM, CLEAR_FAULT, SET_COUNT, MOVE_ABS, MOVE_REL, VALVE_SET) goes
    through that queue, and its results come back separately as tickets; the config write is run by the link worker
    itself, serialised with the queue, the stale command that `resolve_stale()` re-drives under the stop latch is
    written outside the queue, and HOST_HB is written by the leased heartbeat on #2 (`docs/HEAD-BACKEND.md` §2.4).
  - **The stop never enters the queue.** It goes over the server's pre-opened connection #3, held by a C# stop leg
    inside `webui-server.ps1`. Its `Fire()` makes one non-blocking send with hard short timeouts (a 5 ms attempt at
    the send lock, no read, no wait for a reply); a background keeper does the readback and the H12 verdict, and sends
    the second write only if needed.
  - **H15, and a departure from it.** The sidecar's stop generation moves on a loopback nudge that `Fire()` sends
    before the stop bytes, on the server's HL1 `STOPPED` line, and on an observed STOP_EPOCH advance. "Before" is
    send order on two sockets, not receipt order: a write the sidecar has already put on #1 can still reach the PLC
    before STOP_REQ or after it. One that lands first executes: the stop aborts a move that is still running, but a
    valve-on stays on under the hold policy (under drop the stop turns every valve off) and a SET_COUNT stays in
    effect. One that lands after the latch is refused if it is a move, a valve-on or a SET_COUNT, while a valve-off is
    accepted even under the latch, so under hold a vacuum-off already in flight can still drop a held part. What the
    nudge guarantees is that no new write is dispatched once the sidecar has read it. That window is wider than the
    microseconds H15 describes inside one process, which makes it a departure from H15, part of decision 16 of
    `docs/HEAD-BACKEND.md` §12 and hamed's to accept or refuse. None of this is a safety function.
  - **H14.** The sidecar runs `plc_link.py` unchanged with no stop connection of its own. Its subclass reports the
    stop leg's ACKNOWLEDGED verdict once, so the unchanged `resolve_stale()` can consume a stale command under the
    latch. Consuming it re-drives the stale command once, with the same SEQ and the same content, after a stop and
    into the latched PLC, and only from the Reset route once the operator's answer names its SEQ. A stale command
    that the latch does not gate still executes when it is consumed: a DISARM or a valve-off, and the design treats
    a SET_COUNT as one that may execute too. So under hold, a stale vacuum-off can drop a held part. The Reset
    dialog names the command first (`docs/HEAD-BACKEND.md` §2.4, §4.2 step 5 and §4.3).
  - **Two deviations from H12.** First, on the server's death while the PLC is armed, the sidecar writes STOP_REQ
    once on #2, its heartbeat connection, as an extra beside the watchdog starvation that follows anyway, which the
    design treats as the primary stop in that case (unproven until G6). The reason
    (`docs/HEAD-BACKEND.md` §7.3): H12 puts the stop on its own pre-opened connection, but #3 belongs to the server,
    which has just died, and of the sidecar's two connections #1 may be mid-transaction while #2 is idle once the
    beat has stopped, so the write goes on #2; it is an active stop rather than a wait for the watchdog. Second,
    `Fire()` writes STOP_REQ once with no read first, and the keeper sends the second write of `stop_door_writes = 2`
    only if needed, after reading the reply (the condition is pinned in step S5), where H12 writes twice before any
    read. The reason (`docs/HEAD-BACKEND.md` §2.1 and §6.3): `Fire()` must make one non-blocking send and never wait
    for a reply (its only wait is `Monitor.TryEnter(_sendLock, 5)`, at most 5 ms).
    H12 itself is unchanged; `head-plc/INTERFACE.md` §4.8 carries a one-line note under H12 recording both and the
    H15 departure above.
  *Status, 2026-11-03 (step S5).* The stop leg's code is written as `docs/HEAD-BACKEND.md` section 6.3 states it: `Fire()` writes STOP_REQ once; the keeper writes it a second time only when no reply to the first has come within 50 ms (pending decision 16, labelled in the code, not decided here); and the verdict is the rule of `plc_link._stop_readback`, replayed over `head-plc/host/stop_leg_vectors.txt`. Nothing calls it yet (step S6).

### 4.6 Host changes (later stage; nothing in `webui-server.ps1` or `cycle.ps1` is touched yet)

[Superseded in place, 2026-11-03: the heading above is no longer true. `webui-server.ps1` and `headplc.ps1` have been touched since step S3, under the backend test only, and step S7 adds the sidecar's start, lease, supervision and Reconnect route. See `docs/HEAD-BACKEND.md` section 10.] [Superseded in place, 2026-11-03 (step S7b): under `plc-sim` and `plc-bench` the server now starts the sidecar, sets its nudge port on the stop leg, sends its lease and supervises it from the main loop, has the Reconnect route and sends BYE at shutdown. Nothing of this is wired to a PLC, and `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S7b) records what is not done.]

- Keep the vendor frame strings as the internal command language. Put a pure translator and a
  typed link layer behind the name `Send-Head-Udp`. Keeping the name keeps the call-graph tests
  meaningful. *(Superseded for the host design, 2026-11-02: see the amendment at the end of this section.)*
- **The 12 call sites** (all verified in this worktree). Six of the nine executor primitives
  reach the head.

| Line in `webui-server.ps1` | Function | What it sends |
|---|---|---|
| 1969 | `Invoke-HeadInit` | the 8 parameter `p` frames |
| 1983 | `Invoke-HeadInit` | `00<n>q` per nozzle (vacuum close; a held part falls unless kept) |
| 1998 | `Invoke-HeadInit` | `101w`, the head reset |
| 6629 | `Move-NozzleZ` | the Z lift frame |
| 7224 | `Send-VacuumFrame` | a nozzle's vacuum frame |
| 7274 | `Move-NozzleR` | the rotation frame |
| 7300 | `Start-BlowPair` | `00<n+12>k` |
| 7305 | `Start-BlowPair` | `00<n+12>q` |
| 7320 | `End-BlowPair` | `00<n+12>q` |
| 7352 | `Set-Lamp` | the upper lamp frame |
| 8489 | `Send-StopFrame` | the stop core's board frames |
| 8747 | `Send-SentinelFrame` | the second stop door's board frames |

- **The stop door** on port 8081 copies the sender's source text (`webui-server.ps1:7692`, door
  at `:7619` and `:9450`). That copied text must be self-contained. If it fails to load, the
  door deliberately does not listen. The door also needs its own pre-opened PLC session. *(Superseded for the host design, 2026-11-02: see the amendment at the end of this section.)*
  `scripts/test_stop_sentinel.ps1:152` pins the door's head port to the server's.
- **ICMP gate replacement.** Head commands are refused today by the arm gate, the stop gate, a head restart
  (`head_rebooted`) and the head gate, and the head gate is the only check that a head board exists: this PC's
  port on the head subnet is up, then an ICMP ping answers
  (`Get-HeadBoardProblem` `webui-server.ps1:876`, `Start-HeadPing` `:926`, `Invoke-HeadPingNow`
  `:933`, `Update-HeadPing` `:954`). A ping answers the network stack, not the lifts. Replace it
  with a dedicated link-worker runspace, and synthesise the head reports `Invoke-HeadInit`
  waits for (`webui-server.ps1:1937`; the old board reported `z,<pulses>,s`, `D`, `z1..z8`, `P`,
  `docs/SAFETY-RESIDUALS.md:1755`) and the restart signal. *(Superseded for the host design, 2026-11-02: see the amendment at the end of this section.)*
- **`camera_service.py:512-530`** sends the upper-lamp frames `1025q`/`1025k` straight to the
  head and **bypasses the stop gate**. Re-point it or remove it. The Rust console's `106r` UDP
  sender (`smt-link/src/udp.rs:1035`) and the UI strings that name the head also change. The
  lower lamp (`10190q`/`10190k`) is on the gantry board and does not change.
  *(Written in place by step S13, `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S13): `camera_service.py` no longer sends `1025q`/`1025k` when `head-backend.json` names a PLC backend, and `/api/camera/light` answers `lamp_no_driver`. The Rust console's `106r` sender is step S15's and is not touched.)*
  *(Written in place by step S15, `docs/SAFETY-RESIDUALS.md` (2026-11-03 (software, nothing fitted) - step S15): the Rust console's `106r` sender is handled, in the console and not in `udp.rs`. `POST /api/stop` reads `head-backend.json` after it has sent the gantry frames, and when the file says a PLC backend it does not send the head `106r` and says that the head was not stopped. It does not stop the head PLC: the console has no PLC stop leg, which waits on decision 16. The console's other routes to the head (`reset`, `parameters`, `z_zero`, raw to the head) are not changed.)*
- **Tests and simulator that must change.** 31 scripts reference `Send-Head-Udp` or
  `machine_sim.ps1`. 16 test scripts define their own stand-in `Send-Head-Udp`
  (`test_event_log`, `test_server_start`, `test_board_reports`, `test_stop_during_homing`,
  `test_calibration_file`, `test_motion_primitives`, `test_setup_status`,
  `test_stop_during_waits`, `test_stop_order`, `test_stop_core`, `test_head_commands`,
  `test_supervision`, `test_board_send`, `test_interlocks`, `test_homing_sim`,
  `test_safe_state_output`), plus the simulator `scripts/sim/machine_sim.ps1`. The simulator
  still models 12 lifts (`scripts/sim/machine_sim.ps1:12`) while the server uses 8 nozzles. *(Narrowed for the host design, 2026-11-02: see the amendment at the end of this section.)*
- **Regression oracle:** the repo's golden of the 22 head datagrams of a four-part run
  (`docs/CYCLE.md:750`).

**Amendment, 2026-11-02 (design).** The host design (`docs/HEAD-BACKEND.md`, logged first in the
2026-11-02 design entry) departs from this section in the points below. The heading still holds:
nothing in `webui-server.ps1` or `cycle.ps1` is touched by the design yet.

- **No translator behind the name `Send-Head-Udp`.** `Send-Head-Udp` stays the vendor sender. It gains
  one guard line that fails closed: under any backend other than `vendor-udp` it refuses, and the frame
  is recorded as one that did not leave. Each of the 12 call sites in the table above is handled under a
  PLC backend, most by an early PLC branch; the second and third blow sites get none, because everything that
  reaches them is refused first, and the guard fails closed if either is reached anyway (`docs/HEAD-BACKEND.md`
  §3.3). The vacuum, Z and rotation sites submit a typed operation to
  the queue through `Submit-HeadPlcOp`. The parameter frames (site 1) are not sent; `write_config`
  replaces them inside the PLC arm sequence. HOME (site 3) is never sent; the arm sequence and the
  raise-and-declare sequence replace it. The blow (sites 7 to 9) is refused or unreachable, and the upper
  lamp (site 10) is refused. The two stop sites (the stop core's `Send-StopFrame` and the door's
  `Send-SentinelFrame`) send no head frame and record it as not applicable, because the head leg of a stop
  is the C# `Fire()` on #3 and the stop never enters the queue. The reason (§3.1 there): a
  translator behind that name would turn every missed branch into a silent PLC write, where the guard
  turns it into a recorded frame that did not leave. Vendor frames are mapped to PLC operations only by
  pure functions used in tests, never at run time. Under `vendor-udp` the guard does nothing, so the 16
  test stand-ins of `Send-Head-Udp` listed above are not edited and the vendor golden stays
  byte-identical (§9.2 there); the new tests are listed in §9.3 there.
- **The door shares the server's connection #3 through `Fire()`** instead of opening its own PLC
  session. The reason (`docs/HEAD-BACKEND.md` §12.16): a fourth host connection would cost the slot that
  G5 keeps for GX Works2 while commissioning. `Fire()` runs before the door takes its lock and blocks
  neither the door nor the main thread (§6.3 there). The door's runspace learns the backend through
  `$stopSync` and records its head frames as not applicable under a PLC backend (§3.1 there). Accepting or
  refusing this, as part of the software half of the stop and E-stop arrangement for the head, is decision 16 of
  §12 there, open and hamed's;
  the hardware half (3.7) stays open and is not decided by it.
- **The ICMP gate replacement becomes `Get-HeadPlcProblem`**, dispatched from `Get-HeadBoardProblem`
  under a PLC backend (`docs/HEAD-BACKEND.md` §1.2). The link worker lives in the sidecar process, not in
  a PowerShell runspace (4.5, last bullet). `Invoke-HeadInit` gets an early PLC branch,
  `Invoke-HeadInitPlc` (§4.2 there), instead of synthesised vendor reports, and a PLC restart reaches the
  server as the sidecar's HL1 `RESTART` line (§2.3 there). The reason (§4.2 there): a synthesised z1 to zN report
  would claim a home-sensor event that no sensor made (residual 13 of `docs/HEAD-BACKEND.md`), and the PLC's own
  status and tickets carry what the server needs.
  *(Written in place by step S11d: `Invoke-HeadInitPlc` is in `headplc.ps1`, and `Invoke-HeadInit` calls it behind the backend test. It raises the nozzles by count, takes the operator's declarations with `SET_COUNT 0` (never on nozzles 5 and 7, which are declared by a look and host-side), clears the valves with one masked `VALVE_SET`, and returns the nozzles still unknown as `undeclared`. It synthesises no head report. The homing route and `/api/head/z-home` stop before any gantry move when `undeclared` is not empty. See `docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11d. Nothing here passes a gate: the verdict stays NO-GO.)*
  *(Written in place by step S11e: the host now keeps a suspect state for residual 10 of `docs/HEAD-BACKEND.md` (section 4.5) and an E-stop proxy keyed on five events that the server happens to see. A suspect nozzle keeps COUNT_VALID on the PLC; the host refuses to treat it as known, and a person's tick on the Reset dialog, followed by `SET_COUNT 0`, is the only way the host clears it. The proxy is a guess about an event, not a reading of the E-stop, and G0(a) and G0(b) are still unanswered. See `docs/SAFETY-RESIDUALS.md`, 2026-11-04 (software, nothing fitted) - step S11e. Nothing here passes a gate: the verdict stays NO-GO.)*
- **The upper lamp and the Rust console.** `camera_service.py`'s lamp frames are handled in step S13
  (§3.6 there). In step S15 (§10 there) the Rust console refuses the head half of its soft stop, the
  `106r` sender named above, when the backend file says PLC, and says so.
  *(Written in place by step S13: the lamp half of that sentence. The upper lamp is dark under a PLC backend until G3, and the page says so once per session.)*
  *(Written in place by step S15: the Rust console half of that sentence. The console's soft stop sends no head `106r` when the backend file says a PLC backend, says so, and reports the stop as a `StopLegs` with the head leg `NotSent`. A click on the console's STOP under a PLC backend therefore stops nothing on the head; ~~the E-stop and the server's own stop are the stops that do.~~ [Corrected 2026-11-05 (combined review, docs group, item r1-16; `docs/SAFETY-RESIDUALS.md`, "combined review fixes: docs"): the second half of that sentence was false. The E-stop is the only stop known to reach all three controllers, the head included; it is single-channel, has no external device monitoring and no guard interlock, and needs a person. The server's own stop has a head PLC leg only under `plc-sim` and `plc-bench` (step S6), which writes STOP_REQ to the PLC; that leg is designed and simulated and is not proven until the gate passes (G0 to G8 are all open), it sends nothing to the PLC under `plc-t13` and `plc-machine`, and it needs the server running and the stop connection (#3) up. Today the head leg of a software stop reaches no device on the machine.])*

The call-site table above stays as it is; the design's own per-site table is `docs/HEAD-BACKEND.md` §3.3.

### 4.7 Connections and latency

- Plan for at most **three host connections** to the PLC (main, door, link worker). GX Works2
  takes one more slot while commissioning. Polled status blocks are capped (32 words in 1E, 125
  registers in Modbus). *(Roles reassigned for the host design, 2026-11-02: the three are main, hb and stop, with the door on stop; the count, the GX Works2 slot and the block caps are unchanged. See the amendment at the end of this section.)*
- If the clone serves one request per scan, the three share one slot per scan, so the link
  worker's polling competes with commands and the stop.
- Latency is unmeasured. The model (about one scan per request, about two per acknowledged
  command) is a model of an assumption, not a latency budget. Batch writes in blocks, queue
  ahead, set TCP NoDelay, measure (T9).

**Amendment, 2026-11-02 (design).** The host design (`docs/HEAD-BACKEND.md` §2.1, logged first in the
2026-11-02 design entry) uses three host connections:

- #1 `main`, in the sidecar `head_link_service.py`: the queue and the link worker, the status polls
  (every 100 ms, every 50 ms while a ticket is in flight; design values, GUESS) and the gantry-token
  arbiter;
- #2 `hb`, in the sidecar: the leased heartbeat, which writes HOST_HB only while the server's main thread
  keeps renewing a lease (§7.1 there);
- #3 `stop`, in the server: the C# stop leg, shared by `Invoke-Stop` and the 8081 door through `Fire()`,
  with a liveness read every 1 s.

GX Works2 takes a fourth slot while commissioning. G5's count of three host connections is unchanged;
their roles are reassigned (main, hb and stop instead of main, door and link worker): the link worker and the
queued commands share #1, the heartbeat has #2 to itself, apart from the single STOP_REQ the sidecar writes there
when the server dies while the PLC is armed (4.5), the server's main thread has no PLC connection of its
own, and the door shares #3 with the main thread's stops. The reason: the
heartbeat keeps a connection of its own, so a stalled queue cannot stall the beat (rule H3 of
`head-plc/INTERFACE.md` §4.8), and the door sharing #3 keeps the count at three plus GX Works2, which is
what G5 asks for. If the clone serves fewer than four connections, G5 fails. Folding the heartbeat into
#1 is decision 13 of `docs/HEAD-BACKEND.md` §12, recommended no, because a stalled queue would then stall
the heartbeat too.
If the clone serves one request per scan, the polls on #1 and the liveness read on #3 compete with the
commands and the stop for that slot (second bullet above), and the latency stays unmeasured (T9).

### 4.8 What Stage 1 does not touch

`webui-server.ps1`, `cycle.ps1`, every Rust crate and every existing test script. Host
integration is a later stage, after the bench results. *(Superseded for the host design, 2026-11-02: see the amendment in 10.5.)*

### 4.9 Effort (GUESS)

| Part | Working days | Depends on the clone? |
|---|---|---|
| Host, docs and tests | 18 to 26 | No |
| Ladder and bench | 24 to 51 | Yes. The 16-axis ladder alone is 5 to 20 days **or infeasible**. |
| Total | **42 to 77** | More than half |

---

## 5. Interactions with the rest of the machine

- **Stop fan-out.**
  - Today the head leg of every stop (`106r`, blow-close frames) goes to a dead board and
    reaches nothing. The only check that a head board exists is the head gate (port up, ICMP ping
    answered); head commands are also refused by the arm gate, the stop gate and a head restart. Stops are never refused.
  - With the PLC a stop must reach three controllers: the ZMC, the gantry board
    (`192.168.1.116:1000`) and the head PLC.
  - `smt-contract`'s arm gate and admission check are per command, not per link. Nothing models
    "accepted by two of three controllers" (`docs/HARDWARE-FINDINGS.md:2520`). That gap stays
    open.
  - The PLC leg is a network round trip plus an unknown scan coupling. "At least one scan" is a
    model, UNKNOWN for this clone.
- **Gantry versus head.** The PLC cannot see the ZMC. The Z-down-while-gantry-moving interlock
  (`Get-NozzleZDownRefusal`, `webui-server.ps1:6493`) stays host-side. PLC "pulses done" would
  still be a commanded count.
- **Pump and vacuum.** The vacuum pump is on the gantry board and is never switched by the
  cycle. Whether the E-stop cuts the pump is unrecorded (`docs/SAFETY-RESIDUALS.md:4738`).
  Holding a part now depends on two controllers and the E-stop wiring: valves on the PLC can
  drop at a PLC fault while the pump runs, and a pump cut leaves valves energised and vacuum
  decaying.
- **Lamps.** The upper camera lamp (`1025q`/`1025k`) was on the head link. Its new output,
  voltage and current are not recorded. The lower lamp is on the gantry board.
- **Nozzle positions.** The machine is an 8-head machine and the owner has confirmed all eight heads are fitted
  (`docs/HARDWARE-FINDINGS.md` section 3b, 2026-09-18; head load 8 Z, 8 R, 8 coils, 2026-11-01). Head 5 has no
  nozzle *type* recorded in `xzsj.txt`; that is a missing record, not missing hardware. Heads 9-12 cannot be added:
  that would need 24 axes.
- **Mounting and cabling.**
  - The old board sat on the head, and only Ethernet and power went through the drag chain.
  - This PLC needs 16 PUL/DIR cable sets, the valves and the home sensors either through the
    chain or the PLC mounted on the head. Size, weight, vibration retention of about 51 screw
    terminals and 16 plugs, and pulse-cable length and shielding (single-ended 5 V versus
    differential) are all UNKNOWN.
  - Where the old stepper drivers physically sit is also unknown, and has been open since
    2026-10-29.
- **Where the drivers must come from.** If G1 forces replacing the old drivers, their cost and
  mounting are not yet in any plan.

---

## 6. Before powering anything

Thresholds below are engineering judgement, not from a source.

### 6.1 Rules

- **R1.** Do not connect the new controller to the old head wiring, supply or drivers until Part A is done.
- **R2.** Power off and verified discharged before touching any wire. Never connect or disconnect a motor, driver or flat-cable connector under power (burn hypothesis 3).
- **R3.** ESD strap. No megger or hi-pot on unspecified electronics.
- **R4.** Bench work on a separate laptop. Install no seller-supplied software or driver on the machine PC (general practice, unsourced).
- **R5.** Write the docs-first entry before any replacement or wiring (G7).
- **R6 (added 2026-11-02).** Never set a keyword on this board. Do not write the factory's fixed
  super-password string anywhere in this repository, in a log, in a card or in a message: the manual
  (p.11) and the factory diagram print it, and it is deliberately not copied here. The strongest
  kinds of keyword are released only by a full memory clear (DOC p.11; CHAT about 05:27 UTC), so a
  keyword can lock the board for good. Whether a unit already carries a keyword, and what a clear removes
  (the program, the network settings), are not stated and are bench checks (question 38).
- **R7 (added 2026-11-02).** No retentive register is written cyclically until the bench shows
  which ranges are retentive and how they are written. Retention is Flash with no battery (DOC
  p.1); the write timing and endurance are not stated, and `D0` to `D199` and `M0` to `M499`
  ("supports retention", ambiguous) are not known to be safe either. The `head_v0` draft ladder
  breaks this rule today (10.5). It is an open conflict and `head_v0` is not changed by this update.
- **R8 (added 2026-11-02).** The board's network and serial configuration words are changed only
  by the owner at the bench, in GX Works2 on the board alone and on a direct cable, and never by
  this repository's host code or tools: the whole network configuration block (`R30100` to
  `R30156`, which holds the address, the option words, the local ports and the peer addresses and
  ports of all eight sockets, manual pp.108 to 110) and the serial settings (`D8120`, `D8400`). No tool sends anything but a connect to the documented
  default-open sockets (TCP 5556 and 5551, UDP 5558 and 5559) until what they permit is known
  (question 37), and no RS or RS2 instruction and no COM2 setting is used until the bench shows what
  `D8410` to `D8419`, `M8438` and `D8438` hold (HARDWARE-FINDINGS §25.4).
- **R9 (added 2026-11-06).** Before ANY new board (the PLC, a driver board) is powered from the machine's supply,
  measure the supply's output with a multimeter under no load and record the value, the supply's label (model and
  rated output) and the date. The supply's display is not a measurement: it is reported to show 1.5 times its
  setting. Then check every other board on that supply against the measured value, from its own label and silk (the
  Z driver board, reported to have 25 V capacitors, the valves, the 4-channel R driver board, reported to have VM 6 to
  28 V on its silk), and connect none whose limit is below it. A nominal rating is not a limit: for the valves, whose label
  gives `DC24V` and no limit, read the tolerance or maximum that the valve's data sheet or label states; if none is stated,
  record "limit not stated", ask the project, and do not connect the valves until the project has answered (no tolerance is
  chosen here; added in the re-review of fix chain 2, item 17). The thresholds of 6.2 step 2 for a 24 V supply stand (FAIL above 25.0 V,
  investigate above 24.5 V). The PLC's pulse and direction interface should be isolated from the driver side (3.2).
  Bench card A2 carries the steps. A recorded value passes no gate.
- **R10 (added 2026-11-06).** The 24 V main current (the drivers' motor supply and the valves) must not pass through
  the PLC board or through any board that only carries signals. Each branch (Z drivers, R drivers, valves) is fed from
  the supply directly and has its own fuse; the PLC takes a small branch of its own for logic and gives signals only,
  isolated (opto) from the driver side (3.2). Fuse sizes and wire gauge are not set here: they need each driver's set
  current, the number of valves and each valve's current, none of which has been given, and the project's advice on a
  module's reference voltage does not size a fuse or a wire. Before a branch is powered for the first time, with the
  branch disconnected from the supply and from the other branches, the supply unplugged from the mains and the
  capacitors discharged, the resistance between its 24 V and GND at its input is read at time zero and after 5 s and
  recorded (bench card A2 step 8, row A-02f). Suggested criteria, engineering judgement as in 6.2 and cards A4 and A7:
  steady below 10 ohm after 5 s is a short and the branch is not powered; between 10 and 100 ohm is unclear, the number
  is recorded and the branch is not powered until the project answers. Only the short criterion is set. A normal
  reading is not permission to power a branch, powering waits for the project's answer, and a reading does not make an
  old-chain part trusted (G1). The old head board's own reading is row A-11 (card A4). A recorded value passes no gate.
  Reason: hamed reports that the old board's 24 V main current path burned, was connected again and burned again
  (1.2), and no fuse has been seen on that board's 24 V input (photo of the front only).

### 6.2 Part A: find the burn cause (the new board stays in its box)

1. Measure 0 V DC at the old driver power terminals first. Bus capacitors may still hold charge.
2. Old head 24 V supply unloaded. FAIL above 25.0 V, investigate above 24.5 V (the old capacitors were 25 V and the report says never above 24 V). Add a scope capture of the 24 V at the board connector during E-stop press, driver power-up and any connector action, because a meter cannot see spikes. [Added 2026-11-06: the reading is made with a multimeter and recorded with the supply's label and the date, because the supply's own display is reported to show 1.5 times its setting and is not a measurement (R9). The same measurement is required before any new board is powered from this supply, not only in Part A.]
3. Supply under a 0.5 A load (about 48 ohm, at least 25 W). Voltage should drop 1 V or less with no hiccup. Then press the E-stop and record what happens to the head and driver supply. (A 47 ohm resistor on 24 V dissipates about 12 W, so a 10 W part is over its rating.)
4. Ohms from the dead board's 24 V input to GND, 5 V and 3.3 V, power off. A few ohms is a shorted part. [Added 2026-11-06: hamed reports that this board's 24 V main current path burned, was connected again and burned again. A reading near zero ohms from the 24 V input to GND would be consistent with a persistent short (INFERRED). An open or high reading says nothing about the burned place by itself, because a healthy unpowered board also reads high; the burned place is tested by continuity across it. Record the reading in row A-11 (card A4, which has the method), with the side of the burned place the probe was on. Do not connect or bridge the burned place again. This board is not powered again.]
5. Flex the drag-chain motor cables with both ends disconnected and watch the meter.
6. Each motor alone, including the new SAMSR parts: coil A, coil B, coil to body. Two seller sources disagree (0.4 A, 6 ohm, 0.95 mH versus 0.5 A, 11 ohm, 3.3 mH). Read the motor label.
7. Diode-test the old drivers unpowered. Photograph their current settings.
8. Check whether the PSU negative is bonded to chassis.
9. "Cause found" means a measured fault that was fixed or replaced. If every step is normal, treat the old drivers, wiring, supply, new motors, cables and connectors as untrusted.

### 6.3 Part B: new board, power off

1. Macro photos of both sides, every capacitor print straight on, and the large black cans from the side.
2. Capacitors on the 24 V path must read 35 V or more (or the seller states it in writing). **STOP if any reads 25 V.**
3. 24 V to 0 V resistance in both polarities. It must climb past 1 kohm within seconds, and a steady value under 100 ohm means reject. Record 0 V to G0, G1 and the USB, RJ45 and mounting-hole metal.
4. Header pin to 0 V for all 16, and compare them.
5. Diode test on an output to settle sink or source.

### 6.4 Part C: first power, bench supply

- Check the bench leads' polarity at the plug before inserting. Fit only the 24V and 0V wires. Keep Y70-Y75 wires out.
- 24.0 V with a 0.3 A limit. Watch current, heat and rails, then raise the limit stepwise and record the idle current.
- USB-A 5 V rail: record it. Check 0 V to the USB shield first. Do not connect a PC to the USB-A port until its role is known, and never use a plain A-to-A cable (general practice, unsourced).
- Then in order: link, one output with a resistor, one coil with a diode, one driver with no motor, G0 passed, one motor.

---

## 7. Bench acceptance before building anything

The cards for the owner, in Persian, are in `head-plc/bench/BENCH-FA.md`. First contact uses
`head-plc/tools/plc_probe.py`. Nothing of the machine is connected to the board until Part A is done (R1) and G1 to G3
pass. No head motor is connected before G0. Fitting to the head needs all of G0 to G8.

*Updated 2026-11-02:* the table below is unchanged. T0 is partly met (the manual arrived; the header
pinout did not), and what the DOC and CHAT evidence adds to T1 to T14, plus three new tests (T15 to
T17), are in 10.4. The Persian cards in `head-plc/bench/BENCH-FA.md` were updated afterwards on the
same day: T0 to T14 carry the DOC and CHAT expected values, and the cards T15 to T17 exist. Nothing
on any card has been run, and every expected value is DOC or CHAT, never MEASURED.

| Test | What | Pass criterion |
|---|---|---|
| **T0** (free, first) | Obtain the manual, schematic, maker name, firmware version and return terms from the seller, and fit the whole bench window inside the return window. | No manual that names the pulse instructions and the header pinout: stop, treat the PLC as NO-GO for the head. |
| **T1** GX Works2 | On a separate laptop, nothing from the seller on the machine PC. Find which PLC type connects, whether download and run work, and which cable and driver the USB-A port needs. Check 0 V to the USB shield first; never join two host ports with a plain A-to-A cable. | Stable connect and a toggling test program. All pulse tests depend on this. |
| **T2** Scan time and retention | Read the scan time of an empty and of a loaded program. Power-cycle with data in D and M registers and record what survives (the battery footprint is empty). | Both numbers known and the retention behaviour documented. |
| **T3** Outputs at transitions | Before testing, the owner writes the per-line target state for every Y, PUL, DIR and any enable line (from the hold-or-drop decision and each driver's enable polarity). Record every line on RUN to STOP, CPU or watchdog fault, 20 power cycles and Ethernet unplug. | Every line matches its target and no glitch pulse appears on any PUL line. Nothing connected does not prove behaviour with real coils or drivers attached; repeat with the real loads later. |
| **T4** Header levels | Only after T1 gives a working pulse program (idle and active levels need a running low-frequency pulse). Measure differentially between candidate PUL/DIR pairs and each pin to 0 V, with a representative load. Check the 5 V rail budget (32 inputs at 7-16 mA is 224-512 mA). | Inside the old driver's input specification and no 24 V on any header pin. |
| **T5** One axis | Run each pulse instruction the seller names at 1, 10 and 25 kpps, then up to the claimed maximum, captured with a scope or logic analyser. | Frequency within 1%, ramp as documented, exact count over 10^6 pulses, counter readback equal to the captured count. |
| **T6** All 16 at once | Start all 16 at the needed rates, then at the project's target and stress rates, and sweep the total rate to find any aggregate cap. Capture in two runs of 8 channels or with a spare MCU as an edge counter. | Each axis within 1% with exact counts and no cap below the target. |
| **T7** Independent starts | Start axes at random offsets. | No running axis changes frequency or jitter when another starts or stops, and each axis ramps independently. |
| **T8** Stop mid-move | Issue a stop on a moving axis and on all axes. | Pulses after the stop are bounded and documented, and the counter readback equals the capture. |
| **T9** Ethernet while pulsing | With all axes running, measure round-trip p50, p95 and p99 over 1000 reads. Open concurrent connections, including one for GX Works2, and find the limit. Measure contention when all three poll and write together. Test with the PLC in STOP, with the cable pulled (half-open detection), at the 32-word or 125-register request caps, and with a torn-write counter test. Confirm that a remote RUN does not energise outputs or pulses. | No added pulse jitter, p99 within 20 ms (a proposed figure), at least 3 connections plus GX, zero torn writes or the check word catches them. |
| **T10** Soak | 1 to 2 hours with 8 axes pulsing and I/O toggling. | No reset and a stable temperature. |
| **T11** Loads | A 470 ohm resistor rated at least 2 W on an output, then a coil with a diode. Measure release time and flyback on a scope. | ON voltage and OFF leakage as expected, release time known. |
| **T12** Boot to STOP_LATCHED | Power-cycle 20 times and unplug the cable mid-run. | The ladder always comes up with STOP_LATCHED set and no motion commanded, regardless of retention. The pin states at power-up are what T3 records (UNKNOWN until measured), not a safe state. |
| **T13** Stop-path blocking | With the PLC cable pulled and then the PLC in STOP, run the real host stop path and time when the gantry-board and ZMC stop frames leave the PC. Run before relying on any PLC-based stop. | No delay beyond a bound the owner sets, and the stop door still sends. |
| **T14** Before first motor power (after G0 to G2) | With the E-stop and Z-fall facts measured, run one driver with no motor, then one motor uncoupled, with a DC-rated bench isolator on the driver supply (the machine's E-stop is not part of T14; its effect on the head comes from Part A only), the driver supply opened and discharged before any motor is connected or disconnected, then the isolator opened while a motor runs and a Z-fall test onto a soft catch. | The effect of the E-stop on the head is recorded and a back-drivable Z does not endanger a board or feeder. |

---

## 8. Questions for the seller (1 to 26 below, answers in 8.1, follow-ups 27 to 39 in 8.2, the first reply to 27, 32 and 36 in 8.3; English and Chinese)

Send both languages in one message. Do not accept software that is not from the maker's own
channel (R4). *Updated 2026-11-02:* questions 1 to 26 are kept as written. Which of them were
sent is not recorded in this repository; 8.1 states what the evidence now says about each, by
content.

| # | English | 中文 |
|---|---|---|
| 1 | Please send the full manual, wiring diagram, terminal map and schematic for F3U48-30-16H-4AD-2DA-2T-USB-Ethernet. | 请提供型号F3U48-30-16H-4AD-2DA-2T-USB-Ethernet的完整说明书、接线图、端子定义和原理图。 |
| 2 | Who is the maker or brand, and what are the firmware version, date code and technical support contact? Which MCU and Ethernet chip are used? | 厂家或品牌名称是什么？固件版本、生产日期、技术支持联系方式？使用哪款MCU和以太网芯片？ |
| 3 | For each of the 16 four-pin DIR+PUL headers, what is each pin (PUL+/PUL-/DIR+/DIR- or +5V/GND), what is the signal level (5V differential, 5V push-pull, open collector, or 24V), which driver chips are used, and what is the maximum drive current per pin? Can the header 5V rail power driver optocouplers, and at what total current? | 16个DIR+PUL四针插头每一针的定义（PUL+/PUL-/DIR+/DIR-，还是+5V/GND）？信号电平是5V差分、5V推挽、集电极开路还是24V？驱动芯片型号？每针最大驱动电流？插头上的5V能否给驱动器光耦供电，总电流多少？ |
| 4 | Is '16AXIS 400K' 400 kHz per axis or a total for all axes? Can all 16 axes run at once, each with its own independent acceleration and deceleration? | “16AXIS 400K”是每轴400kHz还是16轴合计？16轴能否同时运行，并且各轴独立加减速？ |
| 5 | Which Y points carry the 16 PUL and DIR signals (Y0-Y37?), and are they separate from the general outputs Y40-Y75? | 16轴的脉冲和方向占用哪些Y点（Y0-Y37？），是否与通用输出Y40-Y75独立？ |
| 6 | Which pulse instructions are supported (PLSY, PLSR, PLSV, DRVI, DRVA, ZRN, DSZR) and which vendor extensions exist? What are the instruction names, operand format, maximum axes and an example program for 'Interpolation control'? | 支持哪些脉冲指令（PLSY、PLSR、PLSV、DRVI、DRVA、ZRN、DSZR）及厂家扩展指令？“插补控制”的指令名、操作数格式、最大轴数，并请提供示例程序。 |
| 7 | At which registers can each axis's current pulse count be read back, and how is it cleared? How many pulses are issued after a stop command? | 每个轴的当前脉冲数读回寄存器地址是什么？如何清零？发出停止指令后还会输出多少脉冲？ |
| 8 | Are there really 44 or 48 inputs (silk shows X0-X57) and 28 or 30 outputs (silk shows Y40-Y75)? Are the inputs NPN or PNP, what is the input voltage and threshold, which terminal is S/S or common, and which inputs are high-speed counters? | 输入实际是44点还是48点（丝印X0-X57）？输出是28点还是30点（丝印Y40-Y75）？输入是NPN还是PNP？输入电压和阈值是多少？S/S或公共端是哪个端子？哪几个是高速计数输入？ |
| 9 | Are the outputs NPN or PNP? What is the rated current per point and per group? Do they have flyback diodes and short-circuit protection, and what do G0, G1, 0V and 24V mean (OUT3 has no labelled common)? | 输出是NPN还是PNP？单点和每组额定电流多少？是否带续流二极管和短路保护？G0、G1、0V、24V端子分别是什么含义（OUT3没有标注公共端）？ |
| 10 | What is the supply voltage range and current, is it isolated, and are the 0V/24V/24V terminals at POWER the supply input or an output? Is there an input fuse or TVS, and what is every capacitor's voltage rating (four are not legible)? | 供电电压范围和电流是多少？是否隔离？POWER处的0V/24V/24V端子是电源输入还是输出？有无输入保险丝或TVS？每个电容的耐压是多少（有四个看不清）？ |
| 11 | What state are all outputs (including pulse, direction and any enable lines) in at power-up, reset, RUN-to-STOP, CPU fault, watchdog error and when the Ethernet cable is removed? Is there a hardware watchdog? | 上电、复位、RUN转STOP、CPU故障、看门狗报错以及网线断开时，所有输出（含脉冲、方向、使能）处于什么状态？有没有硬件看门狗？ |
| 12 | Which Ethernet protocol does the RJ45 serve (Modbus TCP, MC 1E or 3E, or a private protocol), on which ports, with what default IP and how many simultaneous connections (we need at least 3, plus GX Works2)? Does it answer in STOP? Is there any authentication, and can remote RUN/STOP be disabled? | 网口支持哪种协议（Modbus TCP、MC协议1E/3E还是私有协议）？端口、默认IP、同时连接数分别是多少（我们至少需要3个，另加GX Works2）？PLC处于STOP时是否仍能应答？是否有认证？能否禁用远程RUN/STOP？ |
| 13 | Which PLC type should be selected in GX Works2, and what are the USB port role (device or host), cable (A-to-A?) and driver? Please do not send any software that is not from the maker's own channel. | GX Works2中应选择哪种PLC型号？USB口是设备口还是主机口？线缆（A对A？）和驱动是什么？请不要提供非厂家官方渠道的软件。 |
| 14 | The battery footprint is empty. How are programs and D/M registers kept after power-off? What is the program capacity, and which FX3U instructions and devices are not supported? | 板上电池座是空的，程序和D/M寄存器断电后如何保存？程序容量多大？哪些FX3U指令和软元件不支持？ |
| 15 | What is the pinout of the pre-crimped cables in the bag, and is it normal that the DA OUT and T+1/T+2 terminals are not fitted? What are the warranty and return terms? | 随货附带的预压端子线的接线定义是什么？DA OUT和T+1/T+2端子未焊接是否正常？质保和退换货条款是什么？ |
| 16 | Is the firmware on this board your own development, or modified from an open-source PLC project or third-party code? If it is based on an existing project, please name the project and its source. Please give the full MCU part number (including package), the firmware version string and the production date. | 这块板子的固件是你们自己开发的，还是基于开源PLC项目或第三方代码修改的？如果基于现有项目，请写明项目名称和来源。请给出MCU的完整型号（含封装）、固件版本字符串和生产日期。 |
| 17 | Can you provide the firmware source code for this exact board? If not, please at least send the compiled hex or bin file, the project file, and a copy of the factory firmware image, so that we can restore the board if the chip is erased by mistake. Is the chip read-protected (RDP)? Is the firmware encrypted, or bound to the chip serial number, a licence file or a time limit? Which tool and which interface (SWD, or BOOT0 with a serial port) do you use to program it? If we read out or erase the chip, can the board still be restored? | 能否提供这块板子固件的源代码？如果不能提供源代码，至少提供编译好的hex或bin文件、工程文件，以及一份出厂固件的备份镜像，以便芯片被误擦除后可以恢复。芯片是否开启了读保护（RDP）？固件是否加密，或与芯片序列号、授权文件、时间限制绑定？你们用什么工具、哪些接口（SWD，或BOOT0加串口）烧录？如果我们读出或擦除芯片，还能恢复吗？ |
| 18 | What hardware generates the 16 pulse streams: MCU timers, DMA, an FPGA or CPLD, or a dedicated pulse chip? Are the pulse counting and the stop point done in hardware, or decided in an interrupt routine? Is the frequency operand 16-bit or 32-bit? Is the acceleration and deceleration of each axis done independently in hardware? How many extra pulses are emitted after a stop command? | 16路脉冲具体由什么硬件产生：MCU定时器、DMA、FPGA/CPLD，还是专用脉冲芯片？脉冲个数的计数和停止点由硬件完成，还是在中断程序里判断？频率操作数是16位还是32位？每一路的加减速是否独立由硬件完成？停止指令发出后还会多输出多少个脉冲？ |
| 19 | On RUN to STOP, are the outputs cleared by software within one scan, or cut by hardware? Is there an "all outputs disabled" function like M8034? Do outputs hold or clear while a program is being downloaded? After a reset or a watchdog reset, for how long are the outputs undriven (floating)? (One open-source firmware we looked at leaves the pins floating for about 2 seconds after every reset.) If the RUN switch is at RUN when power comes on, does the stored program start by itself? | RUN转STOP时，输出是由软件在一个扫描周期内清零，还是由硬件切断？是否有类似M8034的“全部输出禁止”功能？下载程序期间输出是保持还是清零？复位或看门狗复位之后，输出有多长时间处于未驱动（悬空）状态？（我们看过的一份开源固件在每次复位后约有2秒引脚悬空。）如果RUN开关在上电时处于RUN位置，已保存的程序会自动运行吗？ |
| 20 | When the PLC goes to STOP, which D, M, T and C ranges are cleared and which are kept? Is power-off retention done with FRAM or flash? What circuit or condition triggers the save (for example a power-fail detector), and what is the write endurance? | PLC转入STOP时，哪些D、M、T、C区间会被清零，哪些会保留？断电保持使用FRAM还是闪存？由什么电路或条件触发保存（例如掉电检测），写入寿命是多少？ |
| 21 | Is Ethernet enabled at the factory, or must a D register be set and the board power-cycled? What are the default IP, port and Modbus unit id, and can the unit id be changed? Is the MAC address unique per board? Is the frame format of Modbus exception replies standard? Can two requests be sent in one TCP segment? Does it close idle or dead connections (keep-alive)? | 以太网在出厂时是否已启用，还是必须设置某个D寄存器并重新上电？默认IP、端口、Modbus站号分别是多少，站号可以修改吗？每块板的MAC地址是否唯一？Modbus异常应答的帧格式是否标准？能否在同一个TCP包里连发两个请求？是否会关闭空闲或已失联的连接（保活）？ |
| 22 | Is the scan free-running or fixed-period? What is the scan time of an empty program, and can it be read over Ethernet? Are network writes applied only between scans, or can they land in the middle of a scan? Is a write of many registers (up to 123) applied as one block? | 扫描周期是自由运行还是固定周期？空程序的扫描时间是多少，能否通过以太网读出？网络写入只在两个扫描周期之间生效，还是可能落在扫描过程中？一次写入多个寄存器（最多123个）是作为整体生效的吗？ |
| 23 | Please send the Modbus address table for this exact board: the coil addresses for X0-X57 and Y40-Y75 (octal labels), the D register addresses, the special register (D8000 area) addresses, and whether the special registers can be read over Modbus. | 请提供这块板子的Modbus地址表：X0-X57和Y40-Y75（八进制编号）对应的线圈地址，D寄存器地址，特殊寄存器（D8000区）地址，以及特殊寄存器能否通过Modbus读取。 |
| 24 | When the firmware meets an instruction it does not support, does it set a program-error flag (such as M8064 or M8065) and stop, or silently skip it? Do ZRST, BMOV, FMOV and DMOV still work correctly on D registers in a program that has earlier used bit-group operands such as K4M or K2Y? What is the maximum program size in steps, and what happens above it? | 遇到不支持的指令时，固件是置位程序错误标志（如M8064、M8065）并停止，还是静默跳过？在同一个程序里先使用过K4M、K2Y这类位组合操作数之后，ZRST、BMOV、FMOV、DMOV对D寄存器是否仍然正确？程序最大步数是多少，超出后会怎样？ |
| 25 | What do the "48", "30", "16" and "H" in the model name "F3U48-30-16H" stand for? The silk shows X0-X57 and Y40-Y75, while the listing says 44 inputs and 28 outputs. Which is correct? Are Y0-Y37 taken by the 16 pulse and direction signals? | 型号“F3U48-30-16H”中的“48”“30”“16”和“H”分别代表什么？丝印是X0-X57和Y40-Y75，而商品页写的是44入28出，哪一个才是准确的？Y0-Y37是否被16路脉冲和方向信号占用？ |
| 26 | (Ask only if the answer to question 16 says the firmware is based on "Chuanrenji FX3U-IE" or a similar open-source project.) Please explain your relationship to that project, which version you use, and which parts you modified, especially the pulse output (that open-source project has only two pulse outputs, Y0 and Y1, with a 16-bit PLSY frequency operand capped at 32767 Hz), and where the 16-axis pulse code for this board comes from. | （仅当问题16的回答是基于“传人记（Chuanrenji）FX3U-IE”或类似开源项目时再问。）请说明你们与该项目的关系，使用的是哪个版本，哪些部分做了修改，特别是脉冲输出部分（该开源项目只有Y0、Y1两路脉冲，PLSY的频率操作数为16位，上限32767Hz），以及这块板子的16轴脉冲代码是从哪里来的。 |

**Questions 16 to 26 were added on 2026-11-02**, after a third-party firmware tree was read
(`docs/HARDWARE-FINDINGS.md` §24). They extend, and do not replace, questions 1 to 15:

- 16 asks for the firmware's origin, the MCU part and the version. 17 asks for the source or a
  backup image, read protection, binding and the programming interface.
- 18 extends 4, 6 and 7 (the pulse engine and the stop point). 19 extends 11 (output state at
  STOP, reset, download and power-up). 20 extends 14 (what STOP clears, retention). 21 extends 12
  (Ethernet defaults and stack behaviour). 22 asks about scan behaviour and write atomicity. 23
  asks for the Modbus address table. 24 asks about unsupported instructions, block operations
  and program size. 25 asks what the model name and the point counts mean.
- **Send 16 first and wait for the answer. Send 26 only if the answer to 16 names that project or
  a similar one**, because naming a project early invites a yes to please you. Ask for answers in
  writing; a spoken answer is not evidence.
- Questions 16 to 25 are generic. They can also go to the seller of the STM32F4 source project,
  if buying it is still being considered (`docs/HARDWARE-FINDINGS.md` §24.5). Do not send 26 there.
- Nothing the seller sends (hex, tool, driver, project file) is installed on the machine PC or
  flashed. A separate bench laptop only (R4).

### 8.1 What the 2026-11-02 evidence answers (added 2026-11-02)

Status words. **ANSWERED**: a document or the chat gives what the question asked (still DOC or
CHAT, never MEASURED). **PARTLY**: part of the question is answered. **DODGED**: the chat replied
with something that is not an answer to what was asked. **OPEN**: neither a document nor the chat
touches it. **NOT ASKED**: the question's own condition is not met. Page numbers are PDF page
indices; "§25.n" is HARDWARE-FINDINGS. Quoted chat lines are short labels from five screenshots
(about 05:19 to 05:32 UTC); the facts are in §25.

| # | Status | What the evidence says (label) | What is still open |
|---|---|---|---|
| 1 | PARTLY | The 117-page manual and the factory board diagram of the sibling `F3U48-32-16H-CANOPEN` arrived (DOC). | No schematic, no pin map of the pulse plugs, no page that carries this board's own name (scope note, §25.1). |
| 2 | OPEN | The manual says "our company". The chat names the seller shop (Dongguan Zhongye Electronic Industrial Control), which is not the maker. | Maker, firmware version, date code, support contact, MCU, Ethernet chip. |
| 3 | PARTLY | Label order `DIR+ DIR- PUL- PUL+`, "differential", "do not connect 24 V" (DOC, §25.9). | Physical pin order and orientation, level, drive current, driver chips, the 5 V rail. Follow-up 27. |
| 4 | PARTLY | "First 8 axes 300k, last 8 axes 200k" (CHAT; which axes those are is INFERRED). Per-channel ramp registers (DOC). | Whether 400K, 500K or the manual's figure is right; any total or CPU-load limit; whether all 16 run at once. Follow-up 31. |
| 5 | ANSWERED | Pulse Y0 to Y17, direction Y20 to Y37, apart from the general outputs Y40 and up (DOC diagram, §25.2). No chat answer. | The layout of the Y10 to Y17 blocks is not given (follow-up 28). |
| 6 | PARTLY | Instruction names (pp.21, 23, 24) and operands of ZRN, DSZR, DRVI, DRVA, DVIT, PLSV and EXTR (pp.43 to 67); interpolation on the first 8 axes (diagram) (DOC). The chat says there are not many sample programs (CHAT). | PLSY and PLSR operands are not described; whether Y10 to Y17 are accepted; no example for several axes. Follow-ups 29, 30. |
| 7 | PARTLY | The current value sits at the block base (`D8340` and `D8341` for Y0) and ZRN zeroes it at the home end (pp.45 to 47) (DOC). | Any other way to clear it; pulses after a stop (a decelerated stop is documented, a count is not). |
| 8 | PARTLY | CHAT: NPN. DOC: 48 inputs X0 to X57, one labelled COM; fast DOG inputs X0, X1, X4, X5 for ZRN (generic text) and a 200 kHz high-speed input limit (p.25). | 44 against 48; input voltage, threshold, filter; which COM wiring turns an input on; which inputs are high-speed on this board. |
| 9 | PARTLY | DOC: NPN open collector, "24V 3A", coils drawn between +24 V and the output, C0 and C1 on 0 V. CHAT: NPN. | 3 A per point, per group or in total; flyback and short-circuit protection; the meaning of G0, G1, 0V, 24V (C0 and C1 match G0 and G1 by position, INFERRED). |
| 10 | OPEN | The diagram draws 0 V and +24 V on the POWER terminals (DOC). | Supply range, current, isolation, fuse or TVS, capacitor ratings. |
| 11 | DODGED | "Same as Mitsubishi" (CHAT, about 05:32 UTC) in reply to a question asking for each state; the manual is silent (DOC; a text search found nothing). | The state of the pulse, direction and general outputs at power-up, STOP, program error, watchdog, power loss and cable loss; a hardware watchdog. Follow-ups 32, 35. |
| 12 | PARTLY | Default IP, 8 sockets, which sockets are open and on which ports, Modbus TCP as socket mode 3, no authentication described (DOC, §25.8). | The Modbus TCP port; whether it answers in STOP; whether remote RUN and STOP can be disabled; what the programming-port protocol permits. Follow-ups 36, 37. |
| 13 | PARTLY | GXWork2 or GX Developer 8.86 (p.11); a GX Works2 test over serial USB with CPU type FX3U/FX3UC (p.74); an original FX download cable is enough (p.12) (DOC). The USB-A is labelled "U-disk download port" (DOC photo) and the chat says the U-disk has "U-disk generating software" (CHAT). | Which port the p.74 link used; the PLC type for this board; the USB-A file format; the cable. Follow-up 39. |
| 14 | DODGED | Flash, no battery (DOC p.1). The chat says "memory chip" (CHAT), which is not an answer. | Which ranges are retained, how and when they are written, endurance; program capacity (32k steps on p.1, 64,000 on the diagram); unsupported instructions. Follow-up 34. |
| 15 | OPEN | The diagram lists DA-OUT and thermocouple terminals (DOC); nothing says whether they are fitted. | The pinout of the pre-crimped cables; warranty and returns (also 9.3 item 8). |
| 16 | OPEN | Not answered. The manual's only MCU mention is in an overlay-edited cell (§25.12). | Origin of the firmware, full MCU part number, version string, production date. |
| 17 | OPEN | Not answered. | Source or image, read protection, binding, programming interface. Follow-up 39. |
| 18 | PARTLY | Frequency operands of ZRN, DRVI, DRVA and DVIT are 16-bit (10 to 32,767 Hz) or 32-bit (10 to 200,000 Hz); PLSV takes -32,767 to +32,767 Hz or -999,999 to +999,999 Hz (p.58); each channel has its own ramp registers (DOC). | The hardware that makes the pulses; how the stop point is decided; extra pulses after a stop. |
| 19 | DODGED | As 11. The manual: no all-outputs-off flag, no cable-loss text and no power-up statement were found by a text search (DOC). | All of it, including outputs during a download and whether a stored program starts with the switch at RUN. Follow-up 32. |
| 20 | DODGED | As 14. | What STOP clears; Flash against FRAM (DOC says Flash); the save trigger; endurance. Follow-up 34. |
| 21 | PARTLY | Sockets 4 to 7 ship open, so nothing has to be set for those; the default IP; the MAC is readable in `R30109` to `R30111` (DOC). As read, nothing says Ethernet must be enabled or the board power-cycled for them. | The Modbus unit id and TCP port; whether the MAC is unique; exception format; two requests in one segment; keep-alive. Follow-up 36. |
| 22 | PARTLY | Ethernet frames are handled once per user-program scan (p.108) (DOC). "Scan cycle is 10 ns" (CHAT) is the manual's basic instruction speed (p.9, an overlay cell), not a scan time. | Free-running or fixed; empty-program scan time; atomicity of block writes. Follow-up 35. |
| 23 | PARTLY | The serial Modbus table of p.83: `Y0` to `Y377` at 0x3300, `D0` to `D7999` at 0x0000, `D8000` to `D8511` at 0x1F40, `M8000` to `M8511` at 0x1E00, `X0` to `X377` read-only at 0x3400 (DOC). | That it holds over Modbus TCP. Y40 at 0x3320 is arithmetic, INFERRED. Follow-up 36. |
| 24 | OPEN | Program size only, and it is contradictory: 32k steps (p.1, p.9) against 64,000 (diagram). | Behaviour on an unsupported instruction; block instructions after K4M or K2Y; what happens above the limit. |
| 25 | PARTLY | Y0 to Y17 and Y20 to Y37 are the pulse and direction points, so Y0 to Y37 are taken; 48 inputs X0 to X57; 32 outputs on the diagram against 30 on the silk (DOC). | What 48, 30, 16 and H stand for; the listing's 44 in and 28 out; the two outputs the silk lacks. |
| 26 | NOT ASKED | Its condition (the answer to 16 naming that project) is not met, because 16 is unanswered. | Send 26 only on that condition. |

**The owner's first batch to the maker (M1 to M10,
`/mnt/project-files/head-board-burn/manufacturer-questions-batch1-zh-fa.md`)**, by what came back:

| M | Topic | Same as question | Status | What came back |
|---|---|---|---|---|
| M1 | model identity, firmware, MCU | 1, 2, 16, 25 | OPEN | Nothing visible in the five screenshots. The manual and diagram came without a statement of which board they cover (the owner states they apply). |
| M2 | rate with all 16 axes running | 4 | PARTLY | CHAT 300 kHz and 200 kHz; 400K, 500K and the manual's figure not reconciled; total and CPU load unanswered. |
| M3 | header pin order and level | 3 | OPEN | DOC label order only; no physical order, no level. |
| M4 | outputs at the dangerous moments | 11, 19 | DODGED | The register table (a picture) answers sideways; then "same as Mitsubishi". |
| M5 | retention | 14, 20 | DODGED | "Memory chip"; DOC says Flash. |
| M6 | watchdog | 11, 22 | DODGED | "Scan cycle is 10 ns". |
| M7 | inputs | 8 | PARTLY | CHAT NPN; COM wiring and filter not answered. |
| M8 | password | none | ANSWERED | CHAT (about 05:27 UTC): none set at the factory, the programmer sets it, after setting it the memory must be cleared and the program written again, the super-encryption cannot be cracked. Becomes rule R6. |
| M9 | sample programs, firmware | 6, 17 | PARTLY | CHAT: few samples. Firmware update method and version history not answered. |
| M10 | USB flash | 13 | PARTLY | CHAT: "U-disk generating software". File system, file name and format not answered. |

The seller answers in short chat lines and dodges open questions. Ask choice or yes-or-no
questions, ask for written answers, and keep a dodged item UNKNOWN in the documents and the gates.

### 8.2 Follow-up questions 27 to 39 (added 2026-11-02; English and Chinese)

These follow up what 8.1 marks PARTLY, DODGED or OPEN and ask for what the documents proved they
do not hold. Send 27, 32 and 36 first: the pin order and level, the output states and the Modbus
TCP port decide most of the plan. Ask each as a choice or a yes-or-no with a value. **Do not ask
anyone to repeat the factory's super-password string, and do not copy it into a chat or a file.**

| # | English | 中文 |
|---|---|---|
| 27 | For each of the 16 four-pin pulse plugs, please send a photo or drawing of the plug on the board that shows the notch, and give the pin order from pin 1 to pin 4 against the labels DIR+, DIR-, PUL-, PUL+. Is the output a 5 V RS422-type differential line driver? What are the high and low levels, the maximum current per pin, the minimum pulse width and the direction set-up time? Are the two "+" pins driven outputs or a fixed rail? | 请针对16个四针脉冲插头，提供板上插头的照片或图纸（标出缺口方向），并按1到4号针列出与DIR+、DIR-、PUL-、PUL+的对应关系。输出是不是5V的RS422类差分线驱动？高低电平、每针最大电流、最小脉冲宽度、方向信号的建立时间各是多少？两个“+”针是有驱动的输出，还是固定的电源脚？ |
| 28 | The factory table covers Y0 to Y7. For Y10 to Y17, is the layout of each block the same, offsets +0 to +9 from the bases M8470, M8480, M8490, M8500, M8260, M8270, M8280 and M8290 (with the D registers of the same digits)? Please give, for Y10 to Y17, the origin-return mode digit in D8158 or D8159, the origin offset register, the user interrupt flag and the change-during-run bit. | 出厂表只给了Y0到Y7。Y10到Y17的每个区块布局是否相同，即从M8470、M8480、M8490、M8500、M8260、M8270、M8280、M8290（D寄存器数字相同）起偏移+0到+9？请给出Y10到Y17的原点回归模式在D8158或D8159中的位置、原点偏移寄存器、用户中断标志和运行中修改位。 |
| 29 | Do DRVI, DRVA, PLSV, ZRN, DSZR, DVIT, PLSY and PLSR accept Y10 to Y17 as the pulse output? (The manual's footnotes name only Y0 to Y7.) For each, is the direction output an operand, or fixed to Y20 to Y37 by the board? Do ZRN and the EXTR interpolation instructions use the same pairing? | DRVI、DRVA、PLSV、ZRN、DSZR、DVIT、PLSY、PLSR能否把Y10到Y17作为脉冲输出？（手册脚注只写到Y0到Y7。）每条指令的方向输出是操作数，还是由板子固定为Y20到Y37？ZRN和EXTR插补指令是否使用同样的对应关系？ |
| 30 | Please send the operand description of PLSY and PLSR as your firmware implements them (frequency, pulse count, output, direction, ramp), and one example program that runs several axes at once with DRVI or PLSV. | 请提供你们固件实现的PLSY和PLSR的操作数说明（频率、脉冲数、输出、方向、加减速），以及一个用DRVI或PLSV同时运行多个轴的示例程序。 |
| 31 | Can all 16 axes run at the same time, each at its own speed with exact pulse counts, at 300 kHz (the first 8) and 200 kHz (the last 8)? Is there a limit on the total pulse rate or on CPU load? What is the scan time while 16 axes are running? Please answer yes or no for each. | 16个轴能否同时运行，各轴速度独立、脉冲数精确，前8轴300kHz、后8轴200kHz？总脉冲频率或CPU负载是否有上限？16轴运行时的扫描周期是多少？请逐条回答“能”或“不能”。 |
| 32 | For each of three groups (the pulse outputs Y0 to Y17, the direction outputs Y20 to Y37, the general outputs Y40 and up), please say OFF, hold or floating in each case: before the first scan after power-up (and for how many milliseconds), RUN/STOP switch moved to STOP, stop by a communication command, program error, watchdog reset, power loss, Ethernet cable removed. Does a running pulse train stop at once when the PLC goes to STOP? Is there an "all outputs off" flag? Does "same as Mitsubishi" mean OFF? | 对三组输出（脉冲输出Y0到Y17、方向输出Y20到Y37、通用输出Y40及以上），请逐项回答是关闭、保持还是悬空：上电后第一个扫描之前（持续多少毫秒）、RUN/STOP开关拨到STOP、通讯命令停止、程序错误、看门狗复位、断电、网线拔掉。PLC转到STOP时正在输出的脉冲是否立即停止？有没有“全部输出禁止”标志？“跟三菱一样”是否就是指输出关闭？ |
| 33 | For the limit flags (for Y0, M8343 forward and M8344 reverse): is any physical input connected to them, and which one? Or must the program copy a sensor into them? Is the pulse stop command (M8349 for Y0) an input or only a program bit? On a limit flag, is the stop a deceleration or immediate when M8338 is OFF? | 限位标志（以Y0为例，M8343正转极限、M8344反转极限）是否连接了任何物理输入？是哪一个？还是必须由程序把传感器状态复制进去？脉冲停止指令（Y0为M8349）是输入还是仅为程序位？在M8338关闭时，遇到限位标志是减速停止还是立即停止？ |
| 34 | Which D, M and R ranges keep their values over a power loss? Is it Flash, when is it written (at power loss, at each change, on a timer), what happens if power fails during a write, and how many writes does it endure? Is it safe to write D0 to D199, M0 to M499 or D200 to D7999 in every scan? Are R30100 and up kept? | 断电后哪些D、M、R区间会保留数值？是否存在闪存中，何时写入（断电瞬间、每次改变、定时），写入过程中断电会怎样，可擦写多少次？每个扫描周期都写D0到D199、M0到M499或D200到D7999是否安全？R30100以上的寄存器是否保持？ |
| 35 | Is there an independent hardware watchdog? What is the timeout, what do the outputs do after a watchdog reset, and after how many milliseconds does the first scan run again? What is the scan time of an empty program, and can it be read from a register? | 是否有独立的硬件看门狗？超时时间是多少？看门狗复位后输出处于什么状态，多少毫秒后第一个扫描恢复运行？空程序的扫描周期是多少，能否从寄存器读出？ |
| 36 | Modbus TCP: which TCP port does it use? To serve it on socket 0 as a TCP server, is the value H0003 in R30115 correct, and does it take effect at once or after a power cycle? What is the unit id? Does the address table of p.83 apply over Modbus TCP, and is Y40 coil 0x3320? Does it answer while the PLC is in STOP? | Modbus TCP使用哪个TCP端口？要在套接字0上作为TCP服务器提供Modbus从站，是否在R30115中写入H0003？是立即生效，还是断电重启后生效？站号是多少？手册第83页的地址表对Modbus TCP同样适用吗，Y40是否对应线圈0x3320？PLC处于STOP时是否还能应答？ |
| 37 | What do the programming-port protocol sockets (TCP 5556 and 5551) and the UDP sockets (5558 and 5559) permit over the network: program download, device reads and writes, remote RUN and STOP? Is there any authentication? Can they be closed with bit 15 of the option word without losing GX Works2 over USB or the programming port? How is a board recovered after a wrong IP or socket word is written, and when does a new IP take effect? | 编程口协议套接字（TCP 5556和5551）和UDP套接字（5558和5559）通过网络允许做什么：下载程序、读写软元件、远程RUN和STOP？有没有认证？能否通过选项字的第15位把它们关闭，而不影响USB或编程口上的GX Works2？写错IP或套接字选项字后如何恢复？新的IP何时生效？ |
| 38 | Is a keyword already set on this unit, and how can we check without risk? Does a full memory clear also remove the IP and socket settings? Does a keyword also protect Ethernet and Modbus access? We will not set any keyword. How is the unit restored to the factory state? | 这块板子上现在是否已经设置了密码，如何无风险地检查？完全清除存储器是否也会清除IP和套接字设置？密码是否也保护以太网和Modbus访问？我们不会设置任何密码。如何把板子恢复到出厂状态？ |
| 39 | How is the firmware updated, and which version is on this board? Can you send the firmware and its version history? How does the USB-A "U-disk download port" work (file system, file name, program format), and can the U-disk generating software come only through the maker's own channel? Does a program on the U-disk ever load by itself at power-up? | 固件如何升级，这块板子上是什么版本？能否提供固件和版本更新记录？USB-A“U盘下载口”怎么用（文件系统、文件名、程序格式）？U盘生成软件能否只通过厂家官方渠道提供？U盘中的程序是否会在上电时自动载入？ |

### 8.3 The first reply to 27, 32 and 36 (about 10:18 UTC, added 2026-11-02): UNATTRIBUTED, nothing closes

The owner pasted a long Persian text, without saying who wrote it, apparently in reply to questions 27, 32 and 36. It may have been written by a person or by a tool; the text does not say. It is **UNATTRIBUTED** (not CHAT, not DOC; the full comparison with the documents is `docs/HARDWARE-FINDINGS.md` §25.14, logged first in `docs/SAFETY-RESIDUALS.md`, 2026-11-02 later again). Its wording is generic and it cites the manual's own section 8.2 and pp.110 and 111 (two sections of the PDF are numbered 8.2; the option-word table is on p.109, and pp.110 and 111 hold the socket instructions). **Do not record a row of it as a fact about this board.** The status words are those of 8.1: **OPEN** here means a text arrived that is neither a document nor the chat, so the question stays open.

| # | Status | What it gives | What stays open |
|---|---|---|---|
| 27 pin order, level, current | OPEN | A 5 V differential line driver "like an AM26C31", high about 3.5 to 5 V, low about 0 to 0.5 V, up to about 20 mA per pin (chip-class figures, not this board's). Pin order `PUL+ PUL- DIR+ DIR-` with "check the silkscreen", which **matches neither reading of the maker's `+ Y(dir) Y(pulse) +` sketch** | The physical pin order and orientation (the question asked for a picture with the notch), the level, the current, the minimum pulse width, the direction set-up time, whether the `+` pins are driven. No wire is connected on this text. T4 measures it |
| 32 output states | OPEN | Per event: all OFF before the first scan; at STOP pulses OFF at once, direction "hold or OFF", general "hold"; by a communication command all "hold"; program error or watchdog all OFF; power loss "floating or OFF"; cable removed all "hold"; a running pulse train stops at once at STOP | If a communication stop leaves the PLC in STOP, the text contradicts itself (the question asked it as a separate event and the text does not say what the command stops); it contains two non-answers ("hold or OFF", "floating or OFF"), gives no duration before the first scan and answers neither the all-outputs-disabled flag nor the time to the first scan. The lead's OFF reading of "same as Mitsubishi" is **withdrawn** as a working expectation (it never rested on a stated value). T3 measures it, and the hold-or-drop decision stays the owner's |
| 36 Modbus TCP | OPEN | Port 502 (given as the standard Modbus TCP port, not as this board's), station "usually 1", `H0003` in `R30115` "per the manual's table", effect "usually applied fully and stably after a power cycle or a hardware reset" | The manual puts socket 0's local port in `R30123` (default 0), so 502 is a convention, not a documented default. `H0003` is the manual table's composition (bit 15 = 0, type 0 TCP server, mode 3 Modbus TCP slave), INFERRED, not a statement about this board. The slave station number, the port and the moment a socket word takes effect are in no document. **No answer at all** to: does it answer while the PLC is in STOP, does the p.83 table hold over Modbus TCP, is `Y40` coil `0x3320`. Only the owner writes network words (R8) |

**Next, for the owner to decide.** (a) Say whether the seller wrote the text; only then does it become CHAT. (b) Ask 27 again as a request for a photograph or drawing of the plug with its notch, not as a sentence. (c) Do not ask 32 again as text: the target state is the owner's decision first, and T3 is the measurement. (d) Question 28 (`Y10` to `Y17` registers) is untouched and still the next most useful question.

---

## 9. What Stage 1 delivered, and what stays blocked

### 9.1 Stage 1 deliverables (the `head-plc/` tree)

Stage 1 is the work that does not depend on the clone's unknown behaviour, plus tools that will
produce the unknown facts on the bench. The tree is indexed by `head-plc/README.md`. Every program file in it
must start with a header saying it was not compiled or run on the target, and must mark its
clone-dependent parts **CLONE-DEPENDENT**.

| Path | Role | Status it must carry |
|---|---|---|
| `head-plc/README.md` | the index of the tree, with the status of every part | PROPOSAL tree, nothing run on the target |
| `head-plc/INTERFACE.md` | the register contract between host and PLC (section 4.4) | **PROPOSAL**, never run on any PLC |
| `head-plc/regmap.json` | the machine-readable contract (layout id 0x0195), validated by `head-plc/host/regmap_check.py` | **PROPOSAL**; the validator checks the JSON only, not the board |
| `head-plc/host/` | the host side: a pure translator from the vendor frame strings, and a typed link layer | not wired into `webui-server.ps1` or `cycle.ps1`; never run against a real PLC |
| `head-plc/tools/` | tools that produce the unknown facts on the bench, among them `plc_probe.py` (first contact, section 4.3). Python, stdlib only, `python3 -I` | local loopback only until the bench |
| `head-plc/ladder/` | the ladder program for the PLC: ack, heartbeat, watchdog, latched STOP (`head_v0.il.txt`, `head_v0.ladder.txt`), `DEVICES.md` (every device used), `LADDER-README.md`, the module B generator `gen_axis_blocks.py` and its pin table `axis_pins.json` (pul, dir and busy_flag filled from the factory channel table on 2026-11-02, DOC and INFERRED; the bench facts stay null). The motion body is the replaceable part | not compiled (no GX Works2 here); motion body CLONE-DEPENDENT and refused until the remaining nulls of `axis_pins.json` are filled at the bench |
| `head-plc/bench/` | `BENCH-FA.md`, the Persian cards for the owner (tests T0 to T17, Parts A to C; T15 to T17 added 2026-11-02) | for the owner at the bench |

### 9.2 Blocked until the seller's manual and the bench results arrive

*Updated 2026-11-02.* The manual arrived (DOC), so "blocked until the manual" no longer describes
the instruction list, the channel scheme or the register layout. Those are **documented, not
measured**, and what stays blocked is what a document cannot give. The blocked list, as it now
stands:

- The header pin order and level, the concurrency and ramp model (the factory table gives the
  registers, not the behaviour), the output state at STOP, power-up and fault, scan time and
  watchdog, and retentive write behaviour: questions 27, 31, 32, 34 and 35 (answers still open,
  8.1), then tests T1 to T8, T12 and the proposed T15 to T17 (10.4). The pulse instructions'
  names and most operands are DOC; PLSY and PLSR operands, the Y10 to Y17 layout and the
  acceptance of Y10 to Y17 by the instructions are not (questions 28 to 30).
- The Ethernet protocol, ports and connection count: questions 12, 36 and 37, then T9. Until then
  the protocol table in 4.1 has a DOC row for this board and no tested cell.
- The motion ladder body (homing, ramps, completion): CLONE-DEPENDENT. The offline parts that can
  be written now, and the parts that wait for the bench, are in 10.5.
- Host integration into `webui-server.ps1` and `cycle.ps1` (section 4.6): a later stage. *(Superseded for the host design, 2026-11-02: see the amendment in 10.5.)* The
  blocking-versus-queued decision (4.5) came first, and was made on 2026-11-02 (queued).
- Any wiring: G0 to G8.
- `CLAUDE.md` now carries three 2026-11-01 notes: two under the controller table (the head row stays, as a
  record of what the board was and what the host still sends it) and one after the "do not propose" paragraph
  (replacing the head controller is now the owner's own decision; the rule stands for the `ZMC` and the gantry board). The standing order is
  SAFETY-RESIDUALS (2026-11-01, heading at `docs/SAFETY-RESIDUALS.md:5010`), then
  HARDWARE-FINDINGS §23, then `CLAUDE.md`, then the `MigrationGap` rows. Only the last is open.
  *Updated 2026-11-02:* the same order was followed for the maker's documents (SAFETY-RESIDUALS,
  heading at line 5141; then HARDWARE-FINDINGS §25; then this file). `CLAUDE.md` was **not**
  touched by that update, so its head-PLC notes still read as of 2026-11-01; whether it should
  carry a pointer to §25 is a later, separate edit. **Open and recorded as such:** its sentence
  "nothing about it is documented: no manual, maker, pulse-header pinout, instruction list, Ethernet
  protocol or output state at STOP exists for it" is now stale against §25 (SAFETY-RESIDUALS, 2026-11-02
  later entry, open items). The safety wording around it is unchanged and still true.
- `MigrationGap` rows: Z and R scale, home polarity and type, valve polarity, stop behaviour,
  speed and acceleration units, axis assignment, pulse level. Not yet written. The 2026-11-02
  documents add no row and retire none: each is still a bench fact.

### 9.3 Open questions for the owner

1. What are the old stepper drivers (label photo, current DIP or pot setting, input terminals
   PUL+/PUL-/DIR+/DIR-/ENA) and where do they sit (on the head or in the cabinet)? Open since
   2026-10-29. This decides whether the PLC header can drive them at all and whether any driver
   input sits at 24 V.
2. The head 24 V supply with everything disconnected and then under load (fail above 25.0 V),
   a scope capture during E-stop press and driver power-up if possible, and whether the PSU
   negative is bonded to the chassis.
3. With everything unpowered, does each Z carriage hold when pushed by hand? When the E-stop is
   pressed, does the head driver supply go off, do the valves stay energised, does the pump
   stop?
4. During the motor swap: was any connector plugged or unplugged under power; was a driver's
   current pot, DIP switch or the supply voltage touched; were all 8 rotation motors replaced;
   did the Z lifts or the valves also fail; what does the label on a new SAMSR motor say?
5. What are the 9 wired Z home sensors (NPN or PNP, 2 or 3 wire, supply voltage), what happened
   with nozzle 2 on 2026-10-18?
6. Original-file macro photos (not screenshots) of the 16 pulse headers and the chips beside
   them, every capacitor print straight on, the two large black capacitors from the side, the
   back of the board, the MCU with raking light, and one white plug beside a ruler.
7. On a stop or PLC fault, should a held part stay held (the current repo policy) or drop, and
   for how long? Is the upper camera lamp still wired to the head, with what voltage and
   current? Which valve would a purge or blow use on an 8-coil head?
8. What was paid, can the board be returned and for how long, and did the seller promise a
   manual or supply any software or driver? *(Updated 2026-11-02: a manual and a diagram came;
   the chat says a U-disk generating software exists. Nothing about price or returns came, so the
   question stands.)*
9. *(Added 2026-11-02.)* **Sixteen external stepper drivers with differential pulse and direction
   inputs.** The board has none. Which drivers, whether the old ones can be reused (item 1 decides),
   who supplies and mounts them, and how the pulse cables are routed are all unrecorded. This is a
   need on the owner's side, not a decision taken by the evidence.
10. *(Added 2026-11-02, design.)* **Open decisions of the host design.** `docs/HEAD-BACKEND.md` §12 lists
    twenty-one decisions for hamed, each with a recommended option, and records none of them as taken (the
    2026-11-02 design entry). Items 15 to 21 are summarised here:
    - 15, Z home confirmation, sensor or declaration: recommended, until G0 and the T-cards, the operator's declaration ("declared at top by operator") instead of a home-sensor report. **Decided 2026-11-03: option A, the declaration** (`docs/SAFETY-RESIDUALS.md`, entry of that date); option B was not chosen.
    - 16, the stop and E-stop arrangement for the head, software half only: recommended, the arrangement the design implements (§12.16 there; 4.5 to 4.7 here); the hardware half (3.7) stays open, and accepting 16 alone does not meet G7's second clause.
    - 17, nozzles 5 and 7, whose Z moves rule R8 refuses: recommended, parked (no motion, no SET_COUNT by the design's choice, no place in a plan).
    - 18, Z-down at the bench: recommended, the server lowers no Z in `plc-bench`, and a bench Z-down goes through `plc_bench.py`.
    - 19, `gantry.zmc_lost_stops` under a PLC backend: recommended `true` (the default), so a ZMC loss stops the head too.
    - 20, `/api/head/z-zero-here` under a PLC backend: recommended refused, with a pointer to the Reset tick.
    - 21, the bounded waits of the manual routes, of the PLC arm sequence and of the raise and declare sequence (Invoke-HeadInitPlc), which hold their caller where owner decision A's entry says the caller is never held for the PLC's round trip: recommended, keep them as designed (bounded, serving the stop).

    Of these, 16 shares its name with the item open since 2026-11-01 (the notes below, 3.7 and G7), but
    covers only the software half: it puts before hamed the software arrangement the design implements,
    which is new, for him to accept or refuse. The contactor arrangement of 3.7 stays open, and accepting
    16 alone does not meet G7's second clause. §12's item 1, hold or drop, is item 7 here and was already open too. Item 15 removes a sensor check
    that the vendor head reset made, so it is hamed's explicit decision, not a design default. Items 15
    and 17 must each be recorded in a `docs/SAFETY-RESIDUALS.md` entry before step S11 merges. Items 2 to
    10 and 12 to 14 of §12 are open as well and are put to hamed for the first time by the design (the design
    entry names those that take up older questions); item 11 is the T15-14 item that the 2026-11-02 review entry
    left with hamed. All are listed there.

**Note, 2026-11-02 (nothing is decided by it).** Reading one third-party firmware tree
(`docs/HARDWARE-FINDINGS.md` §24, V8.8 only) adds to item 7 and decides nothing. In that tree
outputs are held across a program download and across loss of Ethernet (static reading, INFERRED),
are cleared by a RUN-to-STOP switch and by a brown-out save, and are unconfigured for about 2 s
after every reset, which is INFERRED to mean floating. So the answer to the hold-or-drop question
of item 7 is also a property of what this board does, which only the seller's answers (questions
11 and 19) and the bench tests can show. Item 7 stays **open and the owner's**. Two
other things stay open and are not decided here: whether to read the chip's identification code
and read-protection byte over a debug probe (a separate decision, with its own docs-first entry
before it is done, `docs/HARDWARE-FINDINGS.md` §24.4), and whether to buy the STM32F4 source
project (its pre-payment questions remain the gate, §24.5). The hold-or-drop decision, the stop
and E-stop arrangement for the head, and the blocking-or-queued decision of
`docs/SAFETY-RESIDUALS.md` (2026-11-01, outstanding decisions 1 to 3) are unchanged. (Later the same
day the blocking-or-queued decision was made: queued, 2026-11-02 12:10 UTC, section 4.5.)

**Note, 2026-11-02, later (nothing is decided by it).** The maker's documents and the chat add to
item 7 only one line, "same as Mitsubishi" (CHAT), which names no state. Items 1 to 8 and the
decisions above are exactly where they were: the hold-or-drop decision, the stop and E-stop
arrangement for the head, and the blocking-or-queued decision stay **open and the owner's** (the last
was made later the same day, 12:10 UTC: queued, section 4.5). The
V8.8 note above is a different lineage; where it and §25 disagree for this unit, §25 is the
working assumption, untested. Whether to send follow-up questions 27 to 39 (8.2), and where to
keep the evidence files (they are outside this repository), are the owner's calls.

### 9.4 Residuals (restated, not softened)

From the register (`smt-contract/src/safety_state.rs:156-161`): single-channel safety wiring
(the E-stop needs a person), no external device monitoring, no guard interlock, no
controller-side travel limit. `UnverifiedRotationFeedback` is also active, and it concerns the
R axes whose motors were just swapped. Standing: Y1/Y2 racking undetected, vendor boards
acknowledge nothing (rewrite only after bench proof for the head leg), Z height is a belief.

New open items: the head leg of a stop reaches nothing today; the E-stop is the only stop known
to remove gantry motor power and its effect on the head's driver supply, valve supply, pump and
a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC
is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are
unauthenticated.

Added by the 2026-11-02 evidence (restated from `docs/SAFETY-RESIDUALS.md`, heading at line 5141;
each is a question for this board, not a finding about it): the output state at power-up, STOP,
fault, watchdog, power loss and cable loss is one chat line and no number; the header pin order,
level and drive current are not given; the Y10 to Y17 layout, and whether the instructions
accept those outputs, are not documented; whether any physical input feeds the limit flags is not
stated, and a limit flag is a program bit, so **no controller or drive enforces a travel limit**
still holds; retentive write timing and endurance are not stated; the default-open programming-port
and UDP sockets and the writable Modbus special registers are unauthenticated as documented;
watchdog and scan time are not given; a keyword can lock the board for good (R6); the
`D8410` to `D8419` and `M8438`/`D8438` collisions with the COM2 registers are unresolved; `head_v0` writes cyclically in
ranges that may be retentive (R7). The single-channel E-stop that needs a person, the absence of
external device monitoring and of a guard interlock, `UnverifiedRotationFeedback`, undetected
Y1/Y2 racking, "Z height is a belief" and the three-controller stop gap are unchanged.
**No safety function is claimed anywhere in this document.**

---

## 10. The maker's documents, first contact and the stage plan (added 2026-11-02)

**DOC and CHAT evidence only. Nothing was measured, connected, powered or sent, and the PLC is in
its box. No gate passes (1.3).** The record is `docs/HARDWARE-FINDINGS.md` §25; it was logged first
in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later entry, heading at line 5141). This section is the
working view of it: what arrived, which rows the head design can lean on, how a first contact on
the bench changes, which tests gain a line, and what can be written offline against what waits for
the bench.

### 10.1 What arrived

| Item | What it is | Label |
|---|---|---|
| The manual | 117-page Chinese F3U-series instruction and programming manual (revisions V1.0 2019-11, V1.1 2020-01); it names no maker, no firmware version and no board | DOC |
| The factory board diagram | Terminal layout of `F3U48-32-16H-CANOPEN`: the 16 pulse and direction pairs, the per-channel flag and register bases, and wiring sketches for a driver, inputs and a valve | DOC |
| The factory register table | The layout inside a channel block, columns Y0 to Y7 only | DOC |
| Factory photos | RUN/STOP switch, USB-A "U-disk download port", the 16 four-pin plugs, RS485 and CAN terminals, RJ45, the 422 mini-DIN, the power terminals | DOC |
| Seller chat | Five screenshots, about 05:19 to 05:32 UTC: a rate, NPN, a password answer, "memory chip", "scan cycle 10 ns", "same as Mitsubishi" | CHAT |

The silk reads `F3U48-30-16H-4AD-2DA-2T-USB-Ethernet` and the diagram is for the sibling
`F3U48-32-16H-CANOPEN`. The owner states that both apply to his board, so the facts are DOC on
that statement. The difference is recorded once, in HARDWARE-FINDINGS §25.1, and is not argued
again here. The evidence files are kept outside this repository.

### 10.2 Evidence rows the head design can lean on (each DOC or CHAT, none measured)

| Row | What it says | Label | Source | Used in |
|---|---|---|---|---|
| Channel pairing | 16 pulse channels Y0 to Y7 and Y10 to Y17, pulse Yn with direction Y(n+0o20) (Y20 to Y37), each on a four-pin plug | DOC | diagram, `crop_pulse_headers_pairs.png`; §25.2 | 2, 3.2, G4 |
| Block bases | M and D bases per channel: Y0 8340, Y1 8350, Y2 8360, Y3 8370, Y4 8410, Y5 8420, Y6 8430, Y7 8450, Y10 8470, Y11 8480, Y12 8490, Y13 8500, Y14 8260, Y15 8270, Y16 8280, Y17 8290 (not monotonic; never computed from the channel number) | DOC | `crop_channel_MD_table.png`; §25.2 | ladder generator (10.5) |
| Layout inside a block | Offsets +0 to +9: BUSY monitor, direction, limits, logic inverts, driving, stop command; D side: current value, base, maximum, creep, origin-return speed, acceleration time and deceleration time in ms | DOC for Y0 to Y7; **INFERRED** for Y10 to Y17 | `seller_register_table_8_channels.jpg`; §25.3 | 10.4 (T15), 10.5 |
| Basis where the manual disagrees | The factory table wins: `D8348` acceleration and `D8349` deceleration; ZRN mode in `D8158` and `D8159`; ZRN offset in `D8300` to `D8307`; directions from the diagram, never from a manual example | DOC against DOC | manual pp.44 to 47, 56, 62 to 71; §25.4 | 10.5 |
| Unresolved collisions | (1) The manual gives ~~`D8410` to `D8419`~~ `D8410` to `D8416` to COM2 serial registers (RS2 channel 2, pp.104, 107, 108) and lists `D8419` as a read-only display of unstated scope (p.102) (corrected 2026-11-02, review); the factory table gives `D8410` to `D8419` to the Y4 block. (2) The manual gives `M8438` (COM2 error latch) and `D8438` (COM2 error code) (pp.86, 107); the factory table gives them to the Y6 block's `+8` words (driving flag, acceleration time). The Y6 busy flag `M8430` is not affected. No basis chosen | DOC against DOC | §25.4 | R8, T15 |
| Rates | First 8 axes 300 kHz, last 8 axes 200 kHz (CHAT; which axes is INFERRED). Silk 400K, diagram 500K, manual tables 300K, 500K, 1M, operands of ZRN, DRVI, DRVA and DVIT to 200,000 Hz (32-bit), PLSV to 999,999 Hz (p.58). **Planning ceiling 200 kHz per axis** (this repository's choice, not enforced by the board); 16-axis concurrency and any total or CPU limit unknown | CHAT, DOC | chat 1; manual pp.1, 43, 51, 55, 58, 60, 61, 63; §25.5 | 2.1, G4 |
| Instruction list | PLSY, PWM, PLSR, PLSV, DRVI, DRVA, ZRN, DSZR, DVIT, TBL, EXTR 0 to 2, and the Modbus instructions IVRD, IVWR, IVMC, ADPRW. PLSY and PLSR operands are not described. The footnotes name only Y0 to Y7 as pulse outputs | DOC | pp.19, 21, 23, 24, 44 to 67; §25.6 | 10.5 |
| Hazards | Limit flags are M bits; ZRN stops from creep without deceleration; scan-dependent DOG outside X0, X1, X4, X5; PLSV sign change; BUSY OFF is not stopped; M8029 not set on a mid-move abort; in-RUN edit decelerates the axis | DOC | pp.44 to 70; §25.7 | 1.3 (G6, G8) |
| Ethernet | Default 192.168.0.150/24; 8 sockets; sockets 0 to 3 closed, 4 to 7 open; Modbus TCP only as socket mode 3, port not stated; no authentication described; Modbus-writable Y and special registers | DOC | pp.82, 83, 108 to 113; §25.8 | 4.1, 4.3, 10.3, R8 |
| General outputs and inputs | NPN open collector, "24V 3A"; coils between +24 V and the output; inputs NPN, one COM | DOC, CHAT | diagram, `crop_outputs_power.png`; chat 3 | 3.4, 3.5 |
| Retention | Flash, no battery; `D200` to `D7999` and `R0` to `R32767` retentive; `D0` to `D199`, `M0` to `M499` ambiguous; write timing and endurance not stated | DOC | pp.1, 12 to 18; diagram text; §25.10 | R7, 4.4 |
| Keyword | Strongest kinds released only by a full memory clear; none set at the factory (CHAT); the program must be written again | DOC, CHAT | p.11; chat 5; §25.10 | R6 |

### 10.3 First-contact notes (board alone, bench laptop, nothing connected to any output or header)

These refine 4.3 and Part C. They are procedure proposals for the owner's bench, not something run.

1. **Power and switch.** The board has never been powered. At first power nothing is connected to
   any Y output, pulse plug or input (Part C stands). Put the RUN/STOP switch at STOP first. That
   is a precaution with no documented effect: what the switch does to the outputs is UNKNOWN
   (CHAT claim only), and the stored program's state is unknown.
2. **Address.** DOC default 192.168.0.150/24 (4.1). Direct cable from the bench laptop with a static
   address on 192.168.0.0/24 that is none of .11, .106 and .150; the machine network cable pulled
   and the adapter disabled; no router. A silent board at .150 is a result to record, not a
   conclusion: the address may have been changed, or the manual may not describe this unit.
3. **Order on the wire.** First the link and activity lights and the laptop's ARP table, then
   whether it answers ping (the manual does not say). Then TCP **connects with no data** to the two
   documented open TCP ports (5551 and 5556) and, as a control, to 502 and the others. A closed 502
   is expected: Modbus TCP needs an option word written first (4.2), so it is not "no Modbus".
   No frame goes to 5551, 5556, 5558 or 5559, because the programming-port protocol and the UDP
   search or direct-connect mode are documented as open and their permissions (program transfer,
   device writes, remote RUN and STOP) are not. The factory diagram even claims program download
   "through any communication port" (DOC; no port or tool named), so treat those sockets as able
   to accept a program until proven otherwise.
4. **`plc_probe` as it stands.** `discover` sends 15 read probes (Modbus FC03 and FC01, MC 1E, MC 3E)
   to an open 5551, and 5551 is now a documented default-open programming-port socket whose reply to a
   foreign frame is not stated. **Until a later code stage makes those ports connect-only (10.5), do
   not run `discover` or `udp-discover` against this board, and do not pass 5551, 5556, 5558 or 5559
   through `--ports`.** This revisits `docs/HARDWARE-FINDINGS.md` §24.4 step 5 and the reading of
   5551 there (§25.12). It is a procedure rule only; the tool is not changed by this update.
5. **GX Works2.** §24.4 step 4 stays conditional on the seller stating in writing what the mini-DIN
   port is, its pinout and the cable. The documents do not meet it: the manual says a commercial
   original FX download cable is enough (p.12) and the diagram labels the port "422", but the p.71
   pin table is hand-edited and its text says RS232. The manual's own example connects over serial
   USB with CPU type FX3U/FX3UC (p.74), which is where to start in T1, not a proven type for this
   board. No PC on the USB-A port; no seller software on the machine PC (R4).
6. **Keyword.** Watch whether a connect asks for a keyword, and never set one (R6). A memory clear is
   not a probing step: it removes the program and may remove the network settings (not stated).
7. **What to record at first power.** Idle current, the lights, the board's MAC (documented as readable
   in `R30109` to `R30111`), and then, with the scope on one pulse plug and a meter on a general
   output, the line states at power-up and at the switch (T3 and T4). No driver and no load.
8. **Nothing in 10.3 changes the SWD identification decision of §24.4** (an owner decision with its own
   docs-first entry).

### 10.4 What the evidence adds to each bench test, and three proposed tests

This is a list of additions to the tests of section 7. The Persian cards were updated with these
additions afterwards on the same day (`head-plc/bench/BENCH-FA.md`: T0 to T14 updated, T15 to T17 added,
result rows in `head-plc/bench/RESULTS-FA.md`); this section is the English summary, and the cards
are authoritative for the owner's steps. Nothing on any card has been run.

| Test | Addition from the DOC and CHAT evidence |
|---|---|
| T0 | Partly met: the manual and a diagram arrived, a pinout (physical order and level) did not, and the maker is not named. The NO-GO rule for the head is not discharged. |
| T1 | Try PLC type FX3U/FX3UC first (p.74; unproven). Record whether a keyword is asked for. Use an original FX download cable on the mini-DIN only after the port is identified (10.3 item 5). The USB-A "U-disk download port" is not a PC port. |
| T2 | Test retention per range: `D0` to `D199`, `M0` to `M499`, `D200` to `D7999`, `R0` upward, and whether the network words `R30100` upward survive. One write per step, never a write loop: the endurance is not stated and must not be found by wearing the part. |
| T3 | Lines in three groups: pulse Y0 to Y17, direction Y20 to Y37, general Y40 and up. Add the RUN/STOP switch with a pulse train running. The claims to test are "same as Mitsubishi" (CHAT), which names no state, and the UNATTRIBUTED per-event claims of §8.3; OFF is not the default expectation. |
| T4 | The label order `DIR+ DIR- PUL- PUL+` is known and the physical order is not; find it with a meter and measure between candidate pairs. Find out whether the two "+" pins are driven or fixed. Never 24 V on a pin. |
| T5 | One axis at a time, first on a Y0 to Y7 channel, then on a Y10 to Y17 channel (T15 first). Planning ceiling 200 kHz; the chat claims 300 kHz for the first 8. PLSY and PLSR only if the seller supplies their operands. |
| T6 | Target 200 kHz on all 16; also first 8 at 300 kHz with the last 8 at 200 kHz, as the chat states. Interpolation is DOC for the first 8 axes only and is not planned for the head. |
| T7 | Independent starts: the per-channel ramp registers are documented, the independence is not. |
| T8 | Contact OFF in mid-move is a decelerated stop with M8029 not operating; a running train when the PLC goes to STOP is the open question (no page says). The "pulse stop command" row is a label only. |
| T9 | Add: the open sockets 4 to 7, the maximum simultaneous connections, the option word for a Modbus TCP slave (`H0003` on socket 0 is INFERRED; question 36), whether GX Works2 takes a slot, and frames handled once per scan (so latency follows the scan time, which may change while 16 axes run; measure it). |
| T10 | Add: the ladder under soak writes nothing retentive cyclically (R7). |
| T11 | Unchanged. The "24V 3A" is not known to be per point; no load beyond the test loads. |
| T12 | `D200` (`BOOT_COUNT_LATCHED`) is in the documented retentive class `D200` to `D7999`; the test still holds. |
| T13 | Unchanged. |
| T14 | Unchanged; first motion only after G0 to G2, and with the hazards of 1.3 (G8) in mind. |

New tests (cards T15 to T17 exist in `BENCH-FA.md`; none has been run):

- **T15 Channel blocks Y10 to Y17.** Board alone, nothing connected. For each channel, run one
  slow move and read the BUSY flag, the current value, and the driving flag at the offsets of 10.2;
  time one ramp each way to settle the `D8348` and `D8349` pair; locate the ZRN mode digit and offset
  for the channel. Pass: the layout of each block is confirmed or corrected in writing. A mismatch
  is recorded, not worked around. Read `D8410` to `D8419`, and `M8438`, `D8438` and `D8439` (the
  Y6 block's `+8` and `+9` words, against the manual's COM2 error flag and code), before and after any
  COM2 setting is touched (R8). Read-only.
- **T16 Instruction acceptance, direction pairing and limit flags.** Run each of DRVI, DRVA,
  PLSV, ZRN and DSZR on one channel of each group (and PLSY and PLSR only if their operands are
  supplied). Pass: which instructions accept Y10 to Y17, and which direction output each uses, are
  recorded. Then toggle every input and watch the forward and reverse limit flags (does any input
  feed them?), then copy one input into a flag in the ladder and record the stop.
- **T17 Retention and write behaviour.** With a distinct pattern in each range, power-cycle and
  record what survives, what resets at STOP to RUN, and whether a configured retention range can be
  set from the host as the diagram says. No write loop (R7). Pass: the volatile ranges the cyclic
  words may use are named.

**Added later on 2026-11-02 (section 11).** A card **T18** loads the best-estimate build on the board
alone and sets each estimate against the test that replaces it (table T18T). To give every estimate
a test, small steps were added: T3 step 16 (a stop by GX Works2's own remote STOP, which tests the
unattributed "communication stop: all hold" claim), T8 step 10 (the `+9` pulse stop command instead
of a contact OFF), T15 steps 3, 6, 6b and 6c (the next move after `+9`, a move with `+9` ON, ramp
times 49, 50, 5,000 and 5,001 ms, `M8338` ON and OFF, a maximum-speed word below the command), and
T16 step 3 (the direction level for a positive and a negative move). None has been run.

### 10.5 Stage plan: what can be written offline, and what waits for the bench

**Offline now** means documentation or code that needs no hardware and no packet, written against
DOC rows and carrying their labels (DOC, INFERRED), with every program file headed "not compiled or
run on the target". None of it passes a gate. **Status at the end of 2026-11-02:** the rows marked
DONE were done afterwards on the same branch and the same day (SAFETY-RESIDUALS, 2026-11-02 later
entry, last paragraph); every other row was not. Nothing in a DONE row is MEASURED, and none of them
passes a gate.

| Item | Offline now | What stands in the way or must be decided |
|---|---|---|
| Fill `head-plc/ladder/axis_pins.json` | **DONE in part (2026-11-02):** `pul`, `dir` and `busy_flag` of all 16 axes, each with a `_source` and a tag (DOC for Y0 to Y7; the busy flags of Y10 to Y17 INFERRED in position; the axis-to-header assignment, axis a on channel a, is a PROPOSAL). `family`, `start_timeout_ms`, `ramp_reg_unit`, every `dir_positive_on` and every `ramp_reg` stay **null**, so the generator still refuses to emit (exit 2, 18 values listed) until the bench supplies them. | Two conflicts first, which is why the ramp fields stay null. The file's `ramp_reg_unit` accepted only pulses/s^2 with one 32-bit ramp word per axis; since 2026-11-02, later still, it also accepts "ms" (`head-plc/INTERFACE.md` §7.2, used only by the best-estimate build), and the canonical table keeps it null (updated 2026-11-02, review), while the factory's ramp times are one register each, in milliseconds (one for acceleration, one for deceleration). Its `family` offers PLSY or DRVI, and PLSY's operands are not described. Which header carries which of Z1 to Z8 and R1 to R8 is a wiring fact. |
| Ramp conversion (ACCEL in pulses/s^2 to the factory's ms) | Specify only. **Written later the same day for the best-estimate bench build only** (option A, `head-plc/INTERFACE.md` §7.2, section 11 below); not chosen for the head. | What the ramp time means (the time from which speed to which) is not stated; INFERRED to be base speed to maximum speed, which T15 and T5 must settle. Until then the ladder rejects what it cannot realise, as `INTERFACE.md` section 7 requires. |
| A one-axis motion draft in ladder (DRVI, DRVA, PLSV, ZRN) | Yes, as a draft that is never compiled here. | The four fast DOG inputs are X0, X1, X4 and X5; the other home sensors are scan dependent (DOC). Which X input each Z home sensor uses is the owner's wiring decision. A limit flag is a program bit: the draft copies sensors into flags, and that is an interlock in an uncertified device, not a limit. |
| Modbus address table for this board | Yes: holding address n for `Dn`, coil addresses for Y and X from p.83, labelled DOC with the Y40 arithmetic INFERRED. No frame is sent. | Whether the serial table holds over Modbus TCP (question 36). |
| `plc_probe` | Yes, with tests: make TCP 5551 and 5556 and UDP 5558 and 5559 connect-only, put 5556 in the connect scan, refuse them in `--ports`. | A later code stage. Until then 10.3 item 4 stands. `MACHINE_ADDRESSES` deliberately does not hold .150. |
| `head_v0` retention conflict | Specify only. `head_v0` writes `D100` and the `D500` to `D851` words every scan (`head-plc/ladder/DEVICES.md`), in ranges that may be retentive. The fix is to move them, or slow them, after T17 names the volatile ranges. | No range is documented as volatile for this unit, so the choice waits for T17. `D200` (`BOOT_COUNT_LATCHED`) sits in the documented retentive class and should be confirmed to be written only at boot. `head_v0` is not changed. |
| `regmap.json` and layout id 0x0195 (405) | Unchanged. Any contract change would bump the id; none is planned. | |
| Generator tests for the filled pins | **DONE (2026-11-02):** `head-plc/ladder/test_gen_axis_blocks.py` has a renamed test and a new class `TestShippedPinTable` that pins the filled part to the factory channel table, keeps every bench fact null, forbids a MEASURED tag and a keyword-like digit run in the file, and checks that the shipped table still refuses with exactly 18 of its null bench facts listed (the family, the start timeout and the 16 polarities; the table holds 35 null bench facts, and the ramp fields are not listed while the family is null; updated 2026-11-02, review). | A pass proves the file matches the factory table as transcribed, not that the board does. |
| Persian bench cards | **DONE (2026-11-02):** cards T15 to T17 and the first-contact notes added to `head-plc/bench/BENCH-FA.md` in plain full sentences, result rows in `head-plc/bench/RESULTS-FA.md`, T0 to T14 updated with the DOC and CHAT expected values. | Nothing on a card has been run. Every expected value is DOC or CHAT. |
| `CLAUDE.md` pointer to §25 | Later, a separate edit. **Not done**: its "nothing about it is documented" sentence is stale and is recorded as an open item (SAFETY-RESIDUALS, 2026-11-02 later entry). | See 9.2. |

**Waits for the bench**: the header pin order and level; the output state at power-up, STOP, fault
and cable loss; retention and write behaviour; the Y10 to Y17 layout and the instructions' acceptance
of those outputs; 16-axis concurrency and rates; whether any input feeds the limit flags; the
Modbus TCP port and the option word; whether a keyword is set; scan time and watchdog; the meaning of
the ramp time; the PLC type in GX Works2 and the USB-A role; the `D8410` to `D8419` collision (Y4
against COM2); and the `M8438` and `D8438` collision (Y6 against the COM2 error flag and code).
Host integration (4.6) starts only after G5 and G6. *(Amended 2026-11-02, design: see the next paragraph.)* Suggested order: the answers to questions 27, 32
and 36; T1 to T4 on the board alone; T15 to T17; then the offline fill and generator work above.

**Amendment, 2026-11-02 (design).** The host integration may be written and tested offline and on the bench
now, in steps S0 to S15 of `docs/HEAD-BACKEND.md` §10, which need no hardware (tests against the mock
PLC and the simulator), and then in S16 and S17, which need hamed (a bench session, then the T13 window).
S18, the gate flip, comes only after G0 to G8 pass. Nothing in it becomes usable on the machine before
G5, G6 and the gate file `docs/HEAD-PLC-GATE.json` say GO, except the stop-only `plc-t13` mode, which
runs inside a committed T13 window of at most 120 minutes (when the window's end passes, the running server enters
a safe state and latches `refused`) with STOP_REQ on #3, read-only polls on #1 and
no queued head write, heartbeat, ARM or gantry motion, because T13, and so G6, needs it; the file says
NO-GO with every gate open, and the backend `plc-machine` is refused while it does (§1.4 there). A T13 window
puts the board on the machine PC's network beside the live ZMC and gantry board. Section 7 connects nothing of the
machine to the board until Part A (R1) is done and G1 to G3 have passed, and the single rule of
`head-plc/bench/BENCH-FA.md` connects nothing of the machine, naming the machine computer and the machine network
among it, until the gates (G0 to G8) have passed, with no exception; T13 cannot wait for all of them, because G6
needs T13. Rule R4 of section 6.1 (also R4 in `head-plc/bench/BENCH-FA.md` §3) puts bench work on a separate
laptop, and section 1.1 says to use a separate laptop, not the machine PC, while T13 runs the host stop path on the
machine PC. Whether and how those rules admit the T13 link to the machine PC is hamed's reading and is open
(decision 9 of `docs/HEAD-BACKEND.md` §12); no T13 window is committed before he records it, and in any case not
before Part A is done and G1 to G3 have passed. The mode checks neither: neither hamed's reading nor Part A has a
field in the gate file, and G1 to G3 could be checked through the gate file's per-gate fields, but those are
recorded as `pass` before the overall verdict only if hamed takes decision 12 of `docs/HEAD-BACKEND.md` §12 (step
S14's drop already waits on such a record for G3); whether `plc-t13` should then also require G1 to G3 recorded as
`pass` is open under decision 9 there. The reason for the change of order is
the owner's instruction at 11:56 UTC to write it completely («بنویس کامل»; at 11:58 UTC he gave the target
split: the gantry on the ZMC303X, every nozzle function on the new PLC, the server coordinating both; both
messages are quoted in the 2026-11-02 design entry), and the fact that the offline work (S0 to S15) needs no hardware
and S16 needs only the bench, with nothing of the machine connected; the T13 link to the machine PC in S17 is not
covered by this reason and stays open under decision 9. The design entry adds a third reason: bench T13, which G6 needs, can only run once a host
integration exists (card T13 in `head-plc/bench/BENCH-FA.md` is headed "only after host integration"), so
holding the host integration until after G6 would make G6 unreachable. Status when this was written: S0
only (the design, these amendments, the notes under H3 and H12 in `head-plc/INTERFACE.md`, the gate file and its pin test, logged first in the 2026-11-02 design
entry); no code in `webui-server.ps1`, `cycle.ps1` or any other existing program file has changed. The
suggested order above still holds for the bench work.

## 11. A best-estimate bench build of the whole program (added 2026-11-02, later still)

**Why.** At 10:51 and 10:55 UTC the owner asked for the program to be written in full, each unknown
at what is thought closest to reality, so that the bench tests show which estimates hold
(`docs/SAFETY-RESIDUALS.md`, heading line 5252, logged first; record in `docs/HARDWARE-FINDINGS.md`
§25.15). Read as: a build for the bench. **Not** read as a decision to fit, to pass a gate, or to
take any open owner decision; nothing in the instruction says so.

### 11.1 What exists now

| Piece | What it is | Status |
|---|---|---|
| `head-plc/ladder/axis_pins.json` | The canonical pin table | **Unchanged in value.** Every bench fact stays null (35 fields; the refusal lists 18; corrected 2026-11-02, review, from "(18)"), and `gen_axis_blocks.py` without `--guess` still refuses it with exit 2. Its text notes now point at the guess file and the ms path |
| `head-plc/ladder/axis_pins.guess.json` | One estimate per null field, each with a label (DOC, INFERRED, GUESS), a reason and the bench test that replaces it | A separate file, never merged into the canonical one. MEASURED and CONFIRMED are refused |
| `gen_axis_blocks.py --guess` | Fills **only** the nulls of the canonical table (a canonical value always wins), lists each filled value in a banner at the top of the file and again at the top of module B, puts the four guessed ceilings into the `CAP_*` lines, and refuses an output whose name lacks `.guess.` | Tested offline |
| The millisecond ramp path | Option A of `head-plc/INTERFACE.md` §7.1, written up as §7.2: `t = ceil(1000 x SPEED / ACCEL)` ms into both ramp words, the maximum-speed word := `SPEED`, base := 0, read back in the same scan; a move outside the guessed or documented ranges is refused as a PULSE_ENGINE fault with a reason code | Written for this build; **not chosen for the head** |
| `head-plc/ladder/head_v0.guess.il.txt` and `head_v0.guess.ladder.txt` | Module A (unchanged except the four ceiling lines) plus module B for 16 axes, about 11,700 program steps by the FX step formula (INFERRED; about 11,600 before the reason-4 rungs, updated 2026-11-02, review), and its drawing | Generated and reproducible; a test fails if either differs from what the generator makes from the committed inputs. The drawing carries the IL's BEST-ESTIMATE banner and the note under it, and now carries the GUESS, NOT MEASURED note on the `CAP_*` rung (it carried neither the banner nor that note until 2026-11-02, review; the rung's title "ARM is refused while any is 0" was false for this build, and the drawing now says that title describes `head_v0.il.txt`). Not compiled in GX Works2, not run on any PLC |
| `check_il_parity.py` | A narrow, explicit relaxation of the special-device rule, for module B rungs only (the specials module B is allowed to touch), and `--draw --source`. Since 2026-11-02 (review) module B is the rungs between the `;@B_INSERT_BEGIN` and `;@B_INSERT_END` markers, chosen by position, not by the letter of a rung id | The canonical checks are unchanged |
| Bench card T18 and the added steps of T3, T8, T15 and T16 | Load the build, read the boot state and the scan time, and set each estimate against its test (table T18T) | Nothing has been run |

### 11.2 The estimates, and the test that replaces each

The full list, with the evidence of each, is `docs/HARDWARE-FINDINGS.md` §25.15 and the file itself.
In short: the family `DDRVI` (GUESS; T16, T15B); the start timeout 200 ms (GUESS; T2, T18-08); the
ramp unit ms and the `+8`/`+9` words (DOC; T15-04 to T15-06); the ramp range 50 to 5,000 ms (GUESS, the
original FX3U's; T15-10, T15-18); `M8338` held ON (GUESS; T15-19); the `+9` pulse stop command on an
abort (GUESS; T15 step 3, T8-11, T15-16, T15-17); direction ON = positive (INFERRED; T16-13); the D block
of each channel (DOC, Y10 to Y17 layout INFERRED; T15-03, T15B); the maximum-speed words
(DOC words, PROPOSAL values; T15-20) and the base words (`+2` of each block, `D8342` for Y0; DOC words, PROPOSAL values; no bench step varies them,
so they stay a guess; corrected 2026-11-02, review); the DRVI speed range (DOC, §25.5) and count range (labelled DOC in the guess file, which cites the manual's pp.51 to 54; no section of §25 records it; corrected 2026-11-02, review) (T5, T6); the four ceilings
(GUESS pulse-engine numbers, never mechanical limits; T5 to T7).

### 11.3 What it changes, and what it does not

- **ARM becomes possible with this build** (its ceilings are guesses, not zeros). The canonical
  `head_v0.il.txt` keeps its ceilings at 0, so ARM stays refused there. The host's `CFG_*`
  ceilings must come from the Z and R mechanics (section 2.1), never from the guessed ceilings.
- **An unrealisable move is accepted by module A and then faulted by module B** (PULSE_ENGINE, a
  latched stop), because RANGE is a module A decision and module A is not changed for a guess.
  `INTERFACE.md` §7.2 states this deviation from §7 and the window a host must keep. No host rule
  for it exists; `plc_link.py` and `mock_plc.py` are unchanged. (Overtaken later the same day:
  the bench driver of 11.5 checks the window and `mock_plc.py` has a `guess_ms` model;
  `plc_link.py` still has no rule.)
- **A request on a channel that is still busy is refused (added 2026-11-02, review).** An abort
  clears the axis's contract BUSY bit at once, but the drive contact going OFF gives a decelerated
  stop (§25.7), so the channel's busy flag can still be ON when the next move of that axis arrives.
  As first generated, the build could latch that old flag as the new move's start and report the
  old train's end as FIN. Module B now refuses such a request with reason 4 (`D1100+a` = 4): the
  same path as reason 1, a PULSE_ENGINE fault and a latched stop, with DONE and ABORTED cleared.
  The pulse-seen latch is never set in the request scan (`INTERFACE.md` §7.2). This is the build's
  behaviour, not the board's; how long a channel stays busy after an abort is T8 and T15.
- **Module B writes channel registers on every move,** including the Y4 and Y6 words the manual
  also gives to COM2 (§25.4). The read-back catches a word that did not keep its value, not a word
  that kept it but is not the one the pulse engine reads. T15 step 7 reads those words first.
- **Rule R8 conflict on Y4 and Y6 (added 2026-11-02, review).** R8 (6.1) allows no COM2 setting
  until the bench shows what `D8410` to `D8419`, `M8438` and `D8438` hold, so those words are
  treated as read-only. Yet a move of axis 4 (Z5, channel Y4) writes `D8412`, `D8413` (a 32-bit
  write that covers `D8414` too), `D8418` and `D8419`, and a move of axis 6 (Z7, channel Y6)
  writes `D8438` inside R8's span (its other writes, `D8432` to `D8434` and `D8439`, lie outside
  it). Until hamed resolves the COM2 collision (T15-14) and changes R8, no move on axis
  4 or 6 goes through this build. The bench driver refuses those moves (11.5); the build itself
  does not, so GX Works2 or any other writer can still request one.
- **Retention (R7).** Module B writes its registers per move, not per scan, but it holds the coils
  `M46` and `M8338` ON every scan (`M46` lies in `M0` to `M499`, which the documents call
  "supports retention", ambiguous; the retention class of `M8000` and up is not documented), its
  channel words lie in `D8000` to `D8511`, which the documents mark retentive and which T17 cannot
  test (R8), and its private words `D1000` to `D1115` lie in `D512` to `D7999`, which the documents
  also mark retentive (corrected 2026-11-02, review: this bullet first said only "Module B writes
  per move, not per scan, but its channel words lie in `D8000` to `D8511`"). Module A's
  per-scan words are the larger exposure and the open R7 conflict of 10.5 is unchanged: T18 runs only
  after T17 names those ranges volatile, and no soak with repeated moves is run with this build.
  Row T17-12 of `head-plc/bench/RESULTS-FA.md`, as written, names `D100` to `D199`, `D306` to
  `D369`, `D400` to `D999` and the M bits, and not `D1000` to `D1115` (noted 2026-11-02, review).
- **Motion through the build needs a laptop program.** Module A needs a heartbeat at least every
  500 ms, ARM with the config words and MOVE with a sequence number and check word; that cannot be
  done by hand in GX Works2. Until 2026-11-02 about 12:10 UTC no such program existed; section 11.5
  describes the one written then.
- **Unchanged:** `regmap.json`, the layout id 0x0195 (405), every opcode, code and rejection order;
  the canonical table and build; the gates (G0 to G8 not passed); the verdict (NO-GO for fitting,
  bench evaluation of the board alone on a separate laptop is "proceed"); the open owner decisions
  (hold or drop, and the stop and E-stop arrangement for the head; blocking or queued writes was
  decided later the same day, 12:10 UTC: queued, section 4.5).

### 11.4 Residuals (restated, not softened)

This section adds no safety function and changes no residual. The E-stop is single-channel and
needs a person; there is no external device monitoring and no guard interlock; no controller or
drive enforces a travel limit, and the PLC's limit flags are program bits that this build does not
drive; `UnverifiedRotationFeedback` is active and concerns the swapped R motors; Y1/Y2 racking is
undetected; the vendor boards acknowledge nothing; Z is open loop and a Z height is a belief; whether
a Z carriage holds or falls when its driver loses power is UNKNOWN. The head leg of every software
stop reaches no device today; what the E-stop removes on the head is unrecorded; output state at
STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and
unknown retention, and its Ethernet writes are unauthenticated; a stop must reach three controllers
over three links, and the arm gate and admission check are per command, not per link. The full list
is section 9.4 and the `docs/SAFETY-RESIDUALS.md` entry of 2026-11-02, later still.
**A best-estimate value passes no gate. No safety function is claimed anywhere in this document.**

### 11.5 The bench driver `head-plc/tools/plc_bench.py` (added 2026-11-02, later again)

**Why.** Card T18 step 5 had no steps because nothing could send the heartbeat, ARM and a move
(11.3). At 11:56 and 11:58 UTC the owner asked for everything to be written, ending in coordination
with the ZMC, and described the target split: the gantry on the ZMC303X, every nozzle function on
the new PLC (`docs/SAFETY-RESIDUALS.md`, entry "a bench driver that can write to the head PLC",
logged first). This section is the bench driver only. The host integration and the coordination
with the ZMC are a later step with their own entry.

**What it is.** A laptop program on top of the reference link `head-plc/host/plc_link.py` (three
connections: main, stop door, heartbeat worker). **It writes to the PLC**, unlike `plc_probe.py`.
Python standard library only; run it with `python -I`.

| Mode | What it does | What it writes |
|---|---|---|
| `status` | One read of STATUS, CAPS and the 16 AX_STATUS blocks through the main connection only, printed with the decoded flags | Nothing |
| `session` | An interactive prompt: `status`, `axes`, `window`, `clear`, `arm`, `disarm`, `zero`, `move`, `moveto`, `valve`, `stop`, `stopall`, `help`, `quit` | The heartbeat, the ARM config and every command typed |
| `t18` | The guided motion steps of card T18 (step 5, rows T18-13 to T18-26), one at a time, each with what to watch on the scope and the LEDs and what the build is expected to do | The heartbeat, the config and the commands of each step |

**Guards** (code in a laptop program, none a safety function; the full list is the
`docs/SAFETY-RESIDUALS.md` entry):

- the target is a literal private, loopback or link-local IPv4 address and never one of this
  machine's recorded addresses (the list is imported from `plc_probe.py`; no override);
- nothing runs without `--confirm-bench-only`; the Modbus port has no default (§25.8 does not state it);
- every move is checked against the build's window before it is sent, with the window read from
  `axis_pins.json` and `axis_pins.guess.json` through `gen_axis_blocks.apply_guess`, so the program
  and the build cannot disagree; only a command carrying `--outside-window` is sent outside it, for
  the T18 steps that must show the build refusing such a move;
- CLEAR_FAULT asks the operator to type the STOP_EPOCH just shown (H11);
- Ctrl+C sends the stop through the door first; `quit` switches every valve output off, sends the
  stop and closes, and the PLC's watchdog trips on its own when the heartbeat ends;
- every command and answer is logged to a JSON line before the next action;
- the ARM ceilings default to the assumed mechanics of section 2.1 (Z 1,000 pulses/s and
  20,000 pulses/s², R 5,900 pulses/s and 118,000 pulses/s², GUESS), never to the build's
  pulse-engine ceilings; the valve policy has no default, and the bench choice is not the owner's
  hold-or-drop decision for the head;
- **no move on axis 4 or 6** (added 2026-11-02, review): MOVE_REL, MOVE_ABS and the T18 card are
  refused on axes 4 and 6 (Z5 and Z7, pulse channels Y4 and Y6) before anything is read or
  written, with a message that names rule R8 and the COM2 words, and no flag overrides it. The
  reason: on a move of those channels the best-estimate build writes `D8412`, `D8413` (32-bit, so
  `D8414` too), `D8418` and `D8419` (axis 4) and `D8438` (axis 6), all inside the span `D8410`
  to `D8419` plus `M8438` and `D8438` that R8 (6.1) keeps untouched until the bench shows what it
  holds (§25.4 names `D8410` to `D8416` as RS2 channel-2 registers, lists `D8419` with its scope
  unstated and gives `D8438` to COM2 as an error code; `D8418` is not named there). The refusal lifts only when hamed resolves the COM2 collision
  (T15-14) and changes R8. Reading the status of those axes is still allowed, and so is
  SET_COUNT (`zero`) on them, which writes only the module A mailbox and no channel word. The
  build itself does not refuse such a move (11.3).

**What the T18 steps exercise** (axis 0 by default, the header the scope is on): the boot state,
CLEAR_FAULT with the epoch, ARM, an operator zero, two moves inside the window (−2000 pulses at
500 Hz with a 300 ms ramp, +2000 at 1000 Hz with a 200 ms ramp), two moves module A accepts and the
window refuses (a 5 ms ramp and a 6,667 ms ramp, each expected to end as a PULSE_ENGINE fault with
`D1100` = 1 and no pulse), a stop through the door one second into a 4.3 s move, the next move of the
same axis after that stop, a valve output on and off, a valve output across a stop under the chosen
policy, and the watchdog (heartbeat paused for 1.5 s). The program prints and logs what the PLC
reports; the pulse count and the direction level are what the scope shows, and the operator writes
those into `head-plc/bench/RESULTS-FA.md`. Since 2026-11-02 (review), if the axis's old train is
still running when the next move after the stop arrives, the build refuses that move with reason 4
(`D1100+a` = 4, a PULSE_ENGINE fault, `INTERFACE.md` §7.2). A fault at that step with that
reason is what the build was written to do; it tells the bench that the train outlasted the wait,
which is a T8 question. The T18 card cannot be run on axis 4 or 6 (the guard above).

**Model.** `head-plc/host/mock_plc.py` has an optional body `guess_ms` that applies the §7.2 window
after module A accepts a move and turns a refusal into a PULSE_ENGINE fault with the reason kept. It
is written by the same author as the build, so the tests of the driver against it are circular about
the build's behaviour: they show the driver reads §7.2 as written, never that the board behaves so.
With `guess_decel_on_abort=True` the train runs on after an abort, and a request on that axis while
it runs is refused with reason 4 (BUSY), as in the build; reason 1 wins when both apply (added
2026-11-02, review).

**What it does not change.** No gate, no owner decision, `regmap.json`, the layout id, `plc_link.py`,
either ladder or either pin table. Not run on any PLC.

---

## 12. Host integration design (added 2026-11-02, design, nothing fitted)

`docs/HEAD-BACKEND.md` is the design for choosing the head backend and joining the head PLC to the host,
so that the server coordinates the ZMC (the gantry) and the PLC (every nozzle function), as the owner
asked at 11:56 and 11:58 UTC. It was logged first in the 2026-11-02 design entry. Nothing in it is fitted,
measured or a safety function, and only step S0 exists. Its deviations from this file are amended where
they stand: 1.3, 4.4, 4.5 to 4.8, 9.2 (one mark), 9.3 (item 10) and 10.5.

- **Sidecar.** `head_link_service.py` (Python, started by the server) holds PLC connection #1 `main` (the
  queue of owner decision A, the polls, the gantry-token arbiter) and #2 `hb` (the leased heartbeat).
- **Stop leg.** A C# 5 static class in `webui-server.ps1`, `SmtHeadPlc.V1.HeadPlcStopLeg`, holds #3 `stop`;
  `Invoke-Stop` and the 8081 door share it through `Fire()`, PLC leg first, without blocking.
- **Gantry token** with a `Zmc-Exec` backstop: no gantry move unless every fitted, non-parked Z is at count 0 by PLC
  count (a commanded count, not a measurement), nozzles 5 and 7 carry a current operator declaration, and no Z is
  queued or in flight; no Z down unless the ZMC is idle; under a PLC backend an unknown Z counts as down. Both see
  only what passes through this server and its sidecar: something else commanding the ZMC (ZDevelop, a stray tool)
  is not covered, a writer that reaches the PLC without the sidecar (GX Works2, `plc_bench.py`) bypasses the token
  and the dispatch checks, and the stop core's Y2 relink (`CONNECT`) is outside the token.
- **Per-leg stop outcome:** at most 1 of 3 acknowledged on `vendor-udp`, 2 of 3 on a PLC backend; an
  acknowledgement is a latch read back (the PLC leg) or a return code of 0 (the ZMC leg), not a measurement that
  anything stopped.
- **Gate file.** `docs/HEAD-PLC-GATE.json` says NO-GO with G0 to G8 open, pinned by
  `scripts/test_head_backend_resolve.ps1`; a GO needs hamed's commit and the hash of its entry.
- **Modes** (design §1.4; the server resolves `head-backend.json` to one of them once, at startup, as
  `$script:headBackend`, design §1.2): `vendor-udp` (default, byte-identical), `plc-sim`, `plc-bench`, `plc-t13`,
  `plc-machine` (refused while NO-GO) and `refused`. Nothing falls back from one to another.

**Steps.** S0 to S15 need no hardware. Of them, only one sub-item of S10 (decision 5) and the two decisions to be
recorded before S11 merges (15 and 17) wait on hamed, and the drop half of S14 waits on gate G3. S16 to S18 (bench
session, T13, gate flip) need hamed.

**Residuals (restated, not softened).**

- This section adds no safety function. The design adds residuals 9 to 13 (`docs/HEAD-BACKEND.md` opening block), and
  none is closed.
- PLC Z and R positions are commanded counts, and run-on after an abort is UNKNOWN until T8 and T15 (9); an E-stop
  that cuts the head driver supply mid-move, or unpowered Z carriages that fall (G0(a) and G0(b), both unproven),
  would leave COUNT_VALID set on a wrong count, and every fitted Z is marked suspect only by proxy, on the events the
  server detects, because an E-stop press is recorded nowhere (10); the PLC's interlocks are inside an uncertified
  device and are not a safety function (11); nozzles 5 and 7 are parked, and the gantry relies on an operator's look
  at each Reset (12).
- The E-stop is single-channel and needs a person; no external device monitoring, no guard interlock, and
  no controller or drive enforces a travel limit (the PLC's limit flags are program bits).
- `UnverifiedRotationFeedback` is active (the swapped R motors); Y1/Y2 racking is undetected; the vendor boards acknowledge
  nothing; the effect of `106r` on a Z lift is unproven; Z is open loop and a Z height is a belief, and
  under the design no home sensor confirms a nozzle's top (decision 15); whether a Z carriage holds or
  falls when its driver loses power is UNKNOWN.
- The head leg of every software stop reaches no device today; what the E-stop removes on the head is
  unrecorded; output state at STOP and the burn cause are unknown; the PLC is an uncertified device
  with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
- A stop must reach three controllers over three links; nothing models two of three until steps S4 and
  S6 land, and then only in code; `smt-contract`'s arm gate and admission check stay per command, not
  per link.

The full list is 9.4, 11.4 and the opening block of `docs/HEAD-BACKEND.md`. **No gate passes and the
verdict is unchanged: NO-GO for fitting. No safety function is claimed anywhere in this document.**
