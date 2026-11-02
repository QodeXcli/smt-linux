# Head controller: the F3U48 clone PLC

**DECIDED 2026-11-01. NOT FITTED. NOT POWERED.** Nothing in this document moves or powers
anything. Every physical step is for the owner, at a bench, and a hand on the E-stop does not
by itself protect the head: what the E-stop removes on the head is unrecorded (gate G0).

This is the working document. The evidence record is `docs/HARDWARE-FINDINGS.md` §23, and the
safety entry that came before both is `docs/SAFETY-RESIDUALS.md` (2026-11-01).

**Tags.** CONFIRMED (source named), INFERRED (reasoned, must be checked), GUESS (no evidence
either way), UNKNOWN (nobody has the fact), SELLER (marketing text, not a measurement), SEEN (in
the owner's photo, a phone screenshot of about 6 px/mm), DOC (a primary document that was
opened), PRECEDENT (another clone family, **not this board**).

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
  documented.
- **What decides it is undocumented.** No manual, maker name, pulse-header pinout or instruction
  list exists in anything reachable. Unknown: concurrent axes with independent ramps, exact
  pulse counts, behaviour at stop, output state at STOP, power-up, fault and Ethernet loss, the
  pulse level into the old drivers, and the Ethernet protocol.
- **The PLC acknowledges nothing by itself.** Ack, done, heartbeat and watchdog have to be
  written by us in ladder, on an undocumented engine. Estimate 42 to 77 working days (GUESS),
  more than half of it depending on the clone (section 4.9).
- **Opaque firmware again.** The owner rejected the factory board because its firmware was
  opaque and buggy. This clone is equally opaque, and its maker is not even named.
- **If the seller cannot supply a manual that names the pulse instructions and the header
  pinout, treat the PLC as NO-GO for the head.** Guessing a 16-axis engine through GX Works2 is
  not a plan. Earlier fallback research is in
  `/mnt/project-files/head-board-burn/head-controller-selection-fa.md` (2026-10-29: a TMCM-6110
  option that answers every command with a status). It was **not re-verified** here. Its ZMC416BE
  route was already rejected by the owner (heavy, about 64 motor wires).
- **The PLC does not meet the owner's recorded wish** (2026-10-29) for 4-wire motors screwed
  under the controller's terminals with drivers built in. It emits PUL/DIR only. Sixteen
  external drivers, their supplies and their cables are still needed (section 3).

### 1.2 Gates before the PLC touches the machine

- **G0 (before ANY head motor is connected).** (a) What the E-stop removes on the head is measured: driver supply, valve supply, pump, a held part. (b) With everything unpowered, each Z carriage is pushed by hand: does it hold or fall? (c) A reachable independent isolator sits on the head driver supply during commissioning. This is a bench aid, not a safety function.
- **G1.** Burn cause found, or every old-chain part in the head path is treated as untrusted and replaced. That set includes the old drivers, wiring and supply, and also the new SAMSR motors, their cables and connectors. The motor swap is the only change reported before the failure.
- **G2.** Pulse-header voltage and pinout measured and compatible with the driver's input stage.
- **G3.** A per-line target state is defined first, from hamed's hold-or-drop vacuum decision and each driver's enable polarity. Then output states are measured at RUN to STOP, power-up, CPU or watchdog fault, and Ethernet loss. "All off" is NOT automatically the target (see section 3.6).
- **G4.** Concurrent axes with exact counts and independent ramps proven, at the rates needed now and at the speeds the project wants.
- **G5.** A working Ethernet protocol with at least 3 simultaneous host connections (main, stop door, link worker), plus GX Works2 occupying a slot while commissioning. Two of the documented clone behaviours fail this: the 2-channel Modbus class and the one-connection-per-port MC class.
- **G6.** The ack, heartbeat and watchdog ladder is proven on the bench. The decision on blocking versus queued writes is made (section 4.5). The stop path is shown not to block.
- **G7.** Docs-first entries are written BEFORE any hardware change, including a replacement in Part A, and the stop and E-stop arrangement is decided.
- **G8.** First-motion conditions: axis uncoupled or nozzle clear of board and feeders, low current, slow speed, homing direction and sensor polarity proven on that axis. No controller-enforced travel limit exists; the 42 mm Z limit is host-only.

---

## 2. How it fits the head

| Item | Verdict | Basis |
|---|---|---|
| 8 Z + 8 R pulse axes | FITS by count, zero spare | 16 headers (SEEN). Heads 9 to 12 would need 24 axes and are not needed: the machine is an 8-head machine (`docs/HARDWARE-FINDINGS.md:195`), and `xzsj.txt` has 12 rows with heads 1-8 populated and 9-12 reserved. |
| Pulse rate | Not binding at assumed speeds | See 2.1. |
| Pulse rate at target speeds | UNKNOWN | See 2.1. The old drivers' input bandwidth may limit first. |
| Concurrency | UNKNOWN | Today's cycle moves one nozzle at a time (`docs/CYCLE.md:1041`), so about 2 to 3 moving head axes. A multi-nozzle burst pick, deferred by the repo until after the first real pick run, would need up to 8 Z at once. Size by the project goal, not by today's cycle. |
| Ramps, speed and accel units | UNKNOWN | The old board took 8 `p` frames whose units were never established (`webui-server.ps1:1969`). The clone's ramp is undocumented. |
| 8 vacuum coils | FITS by count | H103-DM (the label reads H103-DM; `CLAUDE.md` writes H1O3-DM): 24 V, 1.2 W, 3/2 NC, 100%ED (CONFIRMED, `docs/HARDWARE-FINDINGS.md:56`). 1.2 W / 24 V = 50 mA each, 0.4 A total (arithmetic). Per-point and per-group rating of the clone UNKNOWN. |
| Blow / purge | OPEN | The owner confirmed 8 coils. The burn report says only suction 1-8 was wired. The host refuses blow (`blow_polarity_unproven`, `webui-server.ps1:5312`, `docs/SAFETY-RESIDUALS.md:4730`, step 20 item 6). Which valve a purge would use on an 8-coil head is unrecorded. An earlier "8 blow coils, 33 outputs" scenario is **withdrawn**. |
| Output budget | FITS, if PUL/DIR are separate points | 8 vacuum + 1 lamp + 16 optional enables is at most 25 of 28-30. Enable lines are optional (section 3.3). Whether the 16 PUL and 16 DIR points are separate from Y40..Y75 is UNKNOWN (seller question 5). |
| Home inputs | FITS by count | 8 of 44-48. The old board had 12 home inputs with 9 wired (burn report, photo-based; `docs/HARDWARE-FINDINGS.md:33`) and a 5V/GND header. Nozzle 2 did not report home on 2026-10-18. The clone's input voltage and type are UNKNOWN (FX3U-style 24 V is an assumption only). |
| R home | None needed | R has no sensor. After any stop its position is recovered only by an operator SET_COUNT (`head-plc/INTERFACE.md` section 4.5). `UnverifiedRotationFeedback` stays an active residual (`docs/SAFETY-RESIDUALS.md:123`). |
| Z feedback | None | Open loop. A pulse counter is the commanded position, not a measured height. Z height stays a belief. |
| Vacuum feedback | None today | The host states "nothing senses the vacuum" (`webui-server.ps1:7231`). The "4AD" silk and the fitted AD INPUT connector are a GUESS at an option, with ranges and any sensor unknown. |
| Valves at STOP or power loss | UNKNOWN | 3/2 NC: de-energised vents, so a held part drops (INFERRED, no datasheet). The repo stop policy is to leave vacuum as it is (`webui-server.ps1:8444-8451`). |

### 2.1 Pulse rate arithmetic

| Quantity | Arithmetic | Result | Status |
|---|---|---|---|
| Z at the host's assumed speed (100 ms/mm = 10 mm/s) | 100 pulses/mm x 10 mm/s | 1,000 pps = **1.0 kpps** | 100 pulses/mm was measured on the **old head chain only** (1000 steps = 10 mm, 2026-10-18, `docs/SAFETY-RESIDUALS.md:1766`; `CLAUDE.md:407` still says unchecked) and is unmeasured on any PLC chain; the speed is "assumed" (`webui-server.ps1:3053`, `ms_per_mm = 100.0`, `source = 'assumed'`) |
| R at the host's assumed speed (3 ms/deg = 333 deg/s) | 17.778 pulses/deg x 333 deg/s | about 5,920 pps = **5.9 kpps** | the 17.778 is `r_steps_per_deg` (`cycle.ps1:1130`), carried over and never measured on this machine (`docs/SAFETY-RESIDUALS.md:3568`), and the R motors were swapped; the speed is "assumed" (`webui-server.ps1:3516`, `ms_per_deg = 3.0`, `source = 'assumed'`) |
| "400K" read as a total over 16 axes | 400 kpps / 16 | **25 kpps** each | UNKNOWN whether "400K" is per axis or total |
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
  the OUT4 plug with Y70-Y75 and may be a load supply rather than the board input.
- No fuse or TVS identified. Three unmarked SMA/SMB-size parts and an empty 2-pad footprint
  beside POWER cannot be excluded. Two buck-style stages and no transformer are visible, so
  logic is probably not isolated from 24 V (INFERRED).
- Capacitors: three read about 6.3 V, one probably 35 V, four (two blue-top, two large black)
  are not legible. The burned board had five 100 uF 25 V capacitors on a 24 V rail. **Any
  capacitor on the new board's 24 V path must read 35 V or more before first power.**
- Put the drivers on a separate fused branch, and the valves on another. Measure the head supply
  first (Part A).

### 3.2 Pulse headers to the old drivers

- Level, pinout and buffer chips are not legible. If the four pins are PUL+/PUL-/DIR+/DIR- (the
  sibling listing says "5V differential"), pin-to-0V readings are meaningless: measure between
  candidate pairs.
- The old board's flat cable (FC-30P) carried Z1-Z12 signals next to 5V/GND/24V. A drive-path
  fault pushing 24 V back into the logic is the burn report's leading hypothesis (hypothesis
  only; photo of the front only).
- ⚠⚠ **Never put 24 V on a header pin.** No series resistor value is given until the old driver
  model and its input stage are identified. Reference values differ by maker: the Leadshine
  DM542E wants 1 kohm at 12 V and 2 kohm at 24 V, while the DM556 ships set for 24 V with
  selector S2 and needs no 2 kohm. A fixed rule can underdrive one driver or fail to protect
  another.
- 5 V budget: if a header 5 V pin feeds driver optos, 32 inputs at 7-16 mA is 224-512 mA from a
  rail of unknown rating. Ask the seller (question 3).

### 3.3 Enable (only if an enable line is wanted)

- Nothing shows the old chain had enable wiring. The flat cable carried Z1-Z12 plus 5V/GND/24V
  only. The header pin functions are unread.
- On the Leadshine DM542E and DM556 drivers (their manuals, read by the research run; the old drivers on this machine are unidentified) an energised ENA disables the drive and an unconnected ENA
  means enabled. With a sink output a dead PLC then leaves motors enabled and holding. If ENA is
  unwired, only removing driver power disables the drive.
- Test each driver. Its behaviour is unknown.

### 3.4 Valve outputs

- NPN sink is probable (weak inference). Prove it with a diode test and a resistor load.
- Group commons: G0 is on OUT1 and G1 on OUT2. OUT3 has no labelled common. OUT4 carries 0V and
  24V next to the board's own power. G0/G1 are not Mitsubishi COM terminals. Establish by
  continuity which common each group returns to, and tie it to the valve-supply 0V.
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
  left of block 1 is probably the common (GUESS).
- Identify each home sensor as NPN or PNP and by supply voltage before choosing. Do not connect
  any 5 V sensor until the input threshold is measured.

### 3.6 Output state at STOP: the target is a decision, not "all off"

- The repo stop policy is that a stop does not drop a held part (`webui-server.ps1:8444-8451`),
  and the E-stop cuts motor power, not pneumatics (`docs/SAFETY-RESIDUALS.md:139-140`).
- On a sink output with energise-to-disable drivers, "all off" means enabled and holding, while
  all valves de-energised means every held part drops.
- **The owner decides hold-or-drop first** (and for how long). G3 tests against that decision.
  Output state at RUN to STOP, power-up, CPU or watchdog fault and Ethernet loss is UNKNOWN for
  this board.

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

### 4.1 Protocol options (every cell for THIS board is UNKNOWN until the seller proves it)

| Option | This board | Same clone class (other products, PRECEDENT) | Real Mitsubishi FX3U family (DOC as extracted by a summarising fetch tool, not re-read) |
|---|---|---|---|
| Modbus TCP server | UNKNOWN (GUESS: likely) | Port 502, server only, **2 or 4 connections** by model. FC03 up to 125 registers. | Not part of FX3U-ENET. A separate -P502 module exists; no mapping table found (INFERRED). |
| MC protocol 1E (A-compatible), binary or ASCII | UNKNOWN | MC "1E" on ports 5551 and 6551; **1 connection per port** in one manual. | FX3U-ENET, -ENET-L, -ENET-ADP: "Subset of A compatible 1E frame". Max 32 words per command. Connections ENET 8, ENET-L 4 (the manual text does not say MELSOFT is inside them). 1E commands 13/14 are remote RUN/STOP. |
| MC 3E / SLMP | UNKNOWN (GUESS: unlikely) | No evidence. | Q/L/iQ families. The SLMP manual does not list FX3U. |
| GX Works2 over Ethernet | UNKNOWN | **Conflicting** in two manuals of the same maker. | A separate "MELSOFT connection", frame not documented in what was read. Shares the connection budget. |
| Vendor-private / "Ethernet BUS" | The silk says "Ethernet BUS" beside "RS485 BUS" and "CAN BUS". It may be the maker's expansion bus, not a server (GUESS). | n/a | n/a |
| Modbus TCP on port 5000 (one third-party tree, Chuanrenji FX3U-IE V8.8; `docs/HARDWARE-FINDINGS.md` §24) | UNKNOWN. The V8.8 image and pin map are REFUTED as this board's; whether the clone derives from that code is UNKNOWN, leaning no. A hypothesis to test, not a protocol to assume. | **V8.8 only** (SOURCE, DOC), one tree and not PRECEDENT of this board's class: server only, port 5000 (not 502), unit id 1 with any other unit dropped without a reply, Ethernet off until `D7000` bit 15 is set and the board is power-cycled, 8 sockets served one per loop pass, no keep-alive, no authentication, exception replies with a wrong length field, `D n` at holding address 4096 + n. Default IP 192.168.1.88. | n/a (not a Mitsubishi design) |
| GX Works2 over Ethernet, in the V8.8 tree | UNKNOWN. The role of the listing's USB-A and mini-DIN is UNKNOWN. | **V8.8 only** (SOURCE, a static finding that can miss things): no Ethernet program-write path; the FX programming protocol is on a serial port (`USART1`). | n/a |

Default IP in the clone class is 192.168.1.18, set through D8470/D8471 (PRECEDENT). For this
board: UNKNOWN.

The default IP in the V8.8 tree is 192.168.1.88 (V8.8 only; UNKNOWN for this board). **It lies
inside the gantry subnet 192.168.1.0/24**, where 192.168.1.116 is a live controller and
192.168.1.106 is the machine PC. If the seller, a capture or a probe result suggests that
default, pull the machine network cable and disable the adapter first, use a direct cable from the
bench laptop, and give the laptop a static address that is none of .116, .106 and .88.
`plc_probe`'s `MACHINE_ADDRESSES` refuses the machine's own addresses and does not hold .88,
because that may be this board's own address (`head-plc/tools/PROBE-README.md`).

### 4.2 Why Modbus TCP first and MC 1E as the fallback

Recommended order, **conditional on the seller proving it**: Modbus TCP, then MC 1E, 3E only if
proven. The reason is connection count (INFERRED from the class manuals):

- With MC on 5551 and 6551 at one connection each and GX Works2 taking 5551, the host gets one
  MC connection. The port-8081 stop door would have no socket.
- Modbus gives 2 to 4 in the class, and its limits are documented.
- Gate G5 asks for at least 3 host connections plus GX Works2. Two documented clone behaviours
  fail it: the 2-channel Modbus class and the one-connection-per-port MC class.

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
  example a nozzle left down. Only the door or the E-stop does.
- Retention is unknown (empty battery footprint). The latched STOP and boot counter must come up
  come up with STOP_LATCHED set (cause BOOT) on every boot.
- ⚠ These are interlocks inside an uncertified device. They depend on the ladder, the scan, the
  pulse engine and the outputs all working. **They are not a safety function.**

### 4.5 Blocking versus queued writes: a decision is required, and it overturns "keep the return contract"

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
  a proof that one works.
- Status: **DECISION REQUIRED, NOT MADE** (gate G6).

### 4.6 Host changes (later stage; nothing in `webui-server.ps1` or `cycle.ps1` is touched yet)

- Keep the vendor frame strings as the internal command language. Put a pure translator and a
  typed link layer behind the name `Send-Head-Udp`. Keeping the name keeps the call-graph tests
  meaningful.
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
  door deliberately does not listen. The door also needs its own pre-opened PLC session.
  `scripts/test_stop_sentinel.ps1:152` pins the door's head port to the server's.
- **ICMP gate replacement.** Head commands are refused today by the arm gate, the stop gate, a head restart
  (`head_rebooted`) and the head gate, and the head gate is the only check that a head board exists: this PC's
  port on the head subnet is up, then an ICMP ping answers
  (`Get-HeadBoardProblem` `webui-server.ps1:876`, `Start-HeadPing` `:926`, `Invoke-HeadPingNow`
  `:933`, `Update-HeadPing` `:954`). A ping answers the network stack, not the lifts. Replace it
  with a dedicated link-worker runspace, and synthesise the head reports `Invoke-HeadInit`
  waits for (`webui-server.ps1:1937`; the old board reported `z,<pulses>,s`, `D`, `z1..z8`, `P`,
  `docs/SAFETY-RESIDUALS.md:1755`) and the restart signal.
- **`camera_service.py:512-530`** sends the upper-lamp frames `1025q`/`1025k` straight to the
  head and **bypasses the stop gate**. Re-point it or remove it. The Rust console's `106r` UDP
  sender (`smt-link/src/udp.rs:1035`) and the UI strings that name the head also change. The
  lower lamp (`10190q`/`10190k`) is on the gantry board and does not change.
- **Tests and simulator that must change.** 31 scripts reference `Send-Head-Udp` or
  `machine_sim.ps1`. 16 test scripts define their own stand-in `Send-Head-Udp`
  (`test_event_log`, `test_server_start`, `test_board_reports`, `test_stop_during_homing`,
  `test_calibration_file`, `test_motion_primitives`, `test_setup_status`,
  `test_stop_during_waits`, `test_stop_order`, `test_stop_core`, `test_head_commands`,
  `test_supervision`, `test_board_send`, `test_interlocks`, `test_homing_sim`,
  `test_safe_state_output`), plus the simulator `scripts/sim/machine_sim.ps1`. The simulator
  still models 12 lifts (`scripts/sim/machine_sim.ps1:12`) while the server uses 8 nozzles.
- **Regression oracle:** the repo's golden of the 22 head datagrams of a four-part run
  (`docs/CYCLE.md:750`).

### 4.7 Connections and latency

- Plan for at most **three host connections** to the PLC (main, door, link worker). GX Works2
  takes one more slot while commissioning. Polled status blocks are capped (32 words in 1E, 125
  registers in Modbus).
- If the clone serves one request per scan, the three share one slot per scan, so the link
  worker's polling competes with commands and the stop.
- Latency is unmeasured. The model (about one scan per request, about two per acknowledged
  command) is a model of an assumption, not a latency budget. Batch writes in blocks, queue
  ahead, set TCP NoDelay, measure (T9).

### 4.8 What Stage 1 does not touch

`webui-server.ps1`, `cycle.ps1`, every Rust crate and every existing test script. Host
integration is a later stage, after the bench results.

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

### 6.2 Part A: find the burn cause (the new board stays in its box)

1. Measure 0 V DC at the old driver power terminals first. Bus capacitors may still hold charge.
2. Old head 24 V supply unloaded. FAIL above 25.0 V, investigate above 24.5 V (the old capacitors were 25 V and the report says never above 24 V). Add a scope capture of the 24 V at the board connector during E-stop press, driver power-up and any connector action, because a meter cannot see spikes.
3. Supply under a 0.5 A load (about 48 ohm, at least 25 W). Voltage should drop 1 V or less with no hiccup. Then press the E-stop and record what happens to the head and driver supply. (A 47 ohm resistor on 24 V dissipates about 12 W, so a 10 W part is over its rating.)
4. Ohms from the dead board's 24 V input to GND, 5 V and 3.3 V, power off. A few ohms is a shorted part.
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

## 8. Questions for the seller (all 26, English and Chinese)

Send both languages in one message. Do not accept software that is not from the maker's own
channel (R4).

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
| `head-plc/ladder/` | the ladder program for the PLC: ack, heartbeat, watchdog, latched STOP (`head_v0.il.txt`, `head_v0.ladder.txt`), `DEVICES.md` (every device used), `LADDER-README.md`, the module B generator `gen_axis_blocks.py` and its null pin table `axis_pins.json`. The motion body is the replaceable part | not compiled (no GX Works2 here); motion body CLONE-DEPENDENT and refused until `axis_pins.json` is filled |
| `head-plc/bench/` | `BENCH-FA.md`, the Persian cards for the owner (tests T0 to T14, Parts A to C) | for the owner at the bench |

### 9.2 Blocked until the seller's manual and the bench results arrive

- The pulse instructions, the header pinout and level, the concurrency and ramp model, the
  output state at STOP, power-up and fault, scan time and retention: seller questions 1 to 11,
  13 and 14, then tests T1 to T8, T12.
- The Ethernet protocol, ports and connection count: question 12, then T9. Until then the
  protocol table in 4.1 has no confirmed cell for this board.
- The motion ladder body (homing, ramps, completion): CLONE-DEPENDENT.
- Host integration into `webui-server.ps1` and `cycle.ps1` (section 4.6): a later stage. The
  blocking-versus-queued decision (4.5) comes first.
- Any wiring: G0 to G8.
- `CLAUDE.md` now carries three 2026-11-01 notes: two under the controller table (the head row stays, as a
  record of what the board was and what the host still sends it) and one after the "do not propose" paragraph
  (replacing the head controller is now the owner's own decision; the rule stands for the `ZMC` and the gantry board). The standing order is
  SAFETY-RESIDUALS (2026-11-01, heading at `docs/SAFETY-RESIDUALS.md:5010`), then
  HARDWARE-FINDINGS §23, then `CLAUDE.md`, then the `MigrationGap` rows. Only the last is open.
- `MigrationGap` rows: Z and R scale, home polarity and type, valve polarity, stop behaviour,
  speed and acceleration units, axis assignment, pulse level. Not yet written.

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
   manual or supply any software or driver?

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
`docs/SAFETY-RESIDUALS.md` (2026-11-01, outstanding decisions 1 to 3) are unchanged.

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
unauthenticated. **No safety function is claimed anywhere in this document.**
