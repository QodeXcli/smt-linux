# plc_probe: first-contact probe for the F3U48-30-16H clone PLC

**Status: NOT RUN ON THE TARGET.** The tool and its tests ran only against local loopback mock servers
written by the tool's author. No PLC and no GX Works2 existed where it was written. A passing test means
"the tool does what its author intended against a model", not "the board will answer". Parts that depend on
the clone's real behaviour are marked CLONE-DEPENDENT in the source.

Purpose: find out which Ethernet protocol the board speaks, before anything else is built on it. It records
what came back (hex), the latency and the connection behaviour. Nobody has those facts from the board today. Since 2026-11-02 there are paper facts
(DOC and CHAT: the maker's manual, diagram and chat lines, `docs/HARDWARE-FINDINGS.md` section 25) and they change the order of first contact, see
"The documented default address" below; they are not measurements. Evidence
background: `docs/HEAD-PLC.md` (section 10 for first contact). Stdlib only. Written for Python 3.8 or newer, but it was only ever run on Python 3.13. Run with `python3 -I`.

> **A second tool lives here and it is not read-only.** `plc_bench.py` (added 2026-11-02) writes to the PLC: the
> heartbeat, ARM, moves, valves and the stop, for card T18 step 5 of `../bench/BENCH-FA.md`. It is run only after the
> probe has found the Modbus port, on the same bench with nothing of the machine connected. It is described in
> `docs/HEAD-PLC.md` 11.5, not here. Nothing in this file applies to it except the address rule, which it imports.

## Read-only is an intention, not a guarantee

- The tool builds read requests only: Modbus FC01 to FC04, MC 1E subheader 00 and 01, MC 3E command 0401.
  There is no builder for any write, no Modbus FC05/06/0F/10, no MC write (1E 02/03, 3E 1401) and no remote
  RUN or STOP (1E 13/14). Every outgoing frame goes through one allow-list guard in one send function.
- That is a fact about the code, checked by the tests. It says nothing about the board. The firmware is
  undocumented, and firmware that misparses a read request may still misbehave. Treat the first run as risky.
- It runs only with `--confirm-all-disconnected`, and prints a banner every time.
- Only D and M devices are read, at address 0. X and Y are not built, because their octal numbering on this
  board is unknown.
- The target must be a literal private, loopback or link-local IPv4 address. No DNS names, no public hosts.
- It **never** talks to this machine's own boards: `192.168.1.116` (gantry), `192.168.2.116` (the head board this PLC
  replaces), `192.168.0.11` (ZMC) and the machine PC's addresses are refused even with `--confirm-all-disconnected`.
  There is no override. A mistyped `--host` must not send binary frames to a live vendor controller.
  The list is `MACHINE_ADDRESSES` in the source; add an address there when one is recorded.
- The laptop's machine-facing NIC must be disabled while the probe runs (see the bench card T9). A refused address is
  a safety net for a typo, not a substitute for that.
- **Two TCP sockets (5556 and 5551) and two UDP sockets (5558 and 5559) are open by default on this board, with the programming-port protocol and a search and
  direct-connect mode, and no authentication is described** (DOC, `docs/HARDWARE-FINDINGS.md` section 25.8). What those sockets permit (program transfer, device
  writes, remote RUN and STOP) is not stated, and the factory diagram claims program download through any communication port. So a "read" frame sent to them is not
  known to be harmless. The tool's allow-list stops it from building a write; it cannot know what the board does with a foreign read. See the next sections.

## Before you run it

1. A separate laptop, not the machine PC. Nothing from the seller is installed on it.
2. Every output wire, motor, driver, valve coil and sensor is disconnected from the PLC.
3. The laptop is cabled straight to the PLC on its own NIC. No router, no machine network.
4. You know the board's IP address and have set the laptop NIC to the same subnet. The tool does not find IPs. The maker's documents give the factory default
   `192.168.0.150/24` (DOC, unproven on this unit); see "The documented default address" below for how to set the laptop.
5. Note the RUN/STOP switch position (`--note "switch=STOP"`). Results may differ between the two.

## First contact order

Docs before code: this order is the plan, and the planned mode named in step 6 does not exist yet. Each step costs less than the
next and can end the work early. No step connects the board to the machine, and no step sends anything the tool was not already
tested to build. The bench card for this order is card TI in `bench/BENCH-FA.md`.

1. **Macro photos, power off.** Low raking light from a separate torch beside the big chip (as for PH-04 in `bench/BENCH-FA.md`
   section 5; that section says no phone flash, and the phone flash is only a second try if the marking stays unreadable, with
   `-flash` in the file name), the 48-pin chip next to the RJ45, the SOIC-16
   parts by the headers, one output part, the back of the board, and the date or revision line near the axis arrows, with a
   ruler. The marking on the big chip decides whether any firmware family from outside is even possible.
2. **Seller answers, in writing.** Questions 16 to 26 (`docs/HEAD-PLC.md` section 8) and the follow-ups 27 to 39 (section 8.2; 27, 32 and 36 first). A spoken answer is not
   evidence, and neither is a one-line chat reply that names no value (the 2026-11-02 chat is CHAT, not measurement).
3. **Passive observation at first power.** Board alone on the bench supply (Part C), laptop on a direct cable, this tool NOT
   running. Watch the link and activity LEDs, wait at least 10 s and capture only. The laptop's own operating system still sends
   background packets (ARP and others). That is not this tool, but note it. Then, still without this tool: the laptop's ARP table, a ping (the manual does not say
   whether the board answers), and **bare TCP connects with no data** (the laptop's own connect test, closed at once) to the two documented open ports 5556 and 5551 and, as a
   control, to 502 and 5000. A closed 502 is expected: Modbus TCP exists only as a socket mode that must be switched on first. No UDP of any kind. Nothing is sent after a connect.
   Record accept, refuse or time out, and whether the peer closes. A silent board is a result, not a conclusion (the address may have been changed, or the manual may not
   describe this unit).
4. **GX Works2 connection test (conditional).** Only after the seller has stated in writing what the mini-DIN port is and its
   pinout, with the right cable, on the bench laptop only. The connection test only: no read of the program, no download, no
   remote RUN or STOP. Record the PLC type name GX shows (the manual's own example uses FX3U/FX3UC, p.74, DOC and unproven). **Never set a keyword** (rule R6) and never change
   an address, socket or serial word from GX or from any tool (rule R8); watch only whether a connect asks for a keyword.
5. **`discover` is NOT run against this board for now (changed 2026-11-02).** It sends frames only to an open port that is 502, 5551 or 6551 (or one you name with `--ports`),
   and 5551 is now a documented default-open programming-port socket whose reply to a foreign frame is not stated: 15 read probes (Modbus, MC 1E, MC 3E) would go to it. Until a
   later code stage makes 5551, 5556, 5558 and 5559 connect-only (`docs/HEAD-PLC.md` 10.5), **do not run `discover` or `udp-discover` against this board, and do not pass 5551, 5556,
   5558 or 5559 through `--ports`**. This is a procedure rule only; the tool is not changed by it. The rest of this step is how `discover` behaves, for a board that is not this one or
   for later: if only 5000 is open, nothing is sent to it (one connect, then close, so an open 5000 is scan-only). Do not add `--ports 5000`: `discover` would send it MC frames and
   units 0 and 255 (PROPOSAL, not a measured hazard).
6. **`identify --family crj` (conditional, NOT BUILT).** Only if a trigger holds. See "Planned mode" below.

## The documented default address 192.168.0.150 is inside the ZMC subnet (DOC, 2026-11-02)

What the maker's manual says (paraphrased, with the full table in `docs/HARDWARE-FINDINGS.md` section 25.8; nothing here was seen on the board): the address words are
`R30100` to `R30105`, with factory defaults that decode to IP `192.168.0.150`, mask `255.255.255.0` and router `192.168.0.1`; there is no instruction to set the address, and
when a new value takes effect is not stated. There are 8 sockets (the same IP and the same port count as one connection, which is ambiguous for several connections from one
laptop); sockets 4 and 5 are open TCP on ports 5556 and 5551 with the programming-port protocol, sockets 6 and 7 are open UDP on 5558 and 5559, sockets 0 to 3 are closed.
Modbus TCP exists only as a socket mode and **its port is not stated**. No authentication is described, and `Y` and the special registers are writable over Modbus. Frames are
served once per scan, so latency follows the scan time.

- **192.168.0.150 lies inside the ZMC subnet 192.168.0.0/24**, where the ZMC is `192.168.0.11` and the machine PC has an address. Pull the machine network cable and also disable the
  adapter. Use a direct cable from the bench laptop to the board, no router, no default gateway on the laptop. Give the laptop a static address on `192.168.0.0/24` that is none of
  `.11`, `.106` and `.150`. (The board's own address could have been changed, so `.150` is a starting assumption, not a fact.)
- `MACHINE_ADDRESSES` refuses the machine's own addresses today. It deliberately does **not** hold 192.168.0.150, because that is this board's documented own address. The existing
  modes do not warn about it, so apply this note by hand.
- **Read-only first, laptop alone.** The first contact is lights, ARP, ping and bare TCP connects (First contact order, step 3). No frame, no UDP, no probe mode. Any frame to any
  port is a later, separate decision, taken docs-first, once what the open sockets permit is known (question 37).
- **Why not `discover`.** It would send 15 read probes to the open 5551. `udp-discover` sends the same 15 as datagrams to its candidate ports, 5551 among them, and 5558 and 5559 are
  documented open in a search and direct-connect mode. None of those replies is documented. `latency` and `connections` send frames too, so they are used only against a port that
  the owner has first made a Modbus TCP port, never against 5551, 5556, 5558 or 5559. Whether `connections` counts as one connection or several when they come from one address to one
  port is an open question and is itself a bench result.
- **Never set a keyword** (rule R6): the strongest kinds are released only by a full memory clear, which removes the program and may remove the network settings (not stated). The
  factory's fixed super-password string is deliberately written nowhere in this repository. **Never change the address, socket or serial words** from this tool or any software (rule R8):
  that is the owner's act at the bench, in GX Works2, on the board alone.
- **V8.8 is a different lineage.** The next section's address and port (192.168.1.88, port 5000) belong to one third-party firmware tree and stay labelled V8.8 only. For this unit
  the working assumption is the DOC address above, untested. Do not mix the two.

## The family default address 192.168.1.88 is inside the gantry subnet (V8.8 only)

**Since 2026-11-02 the working assumption for this unit is the documented address above, not this one.** A note for the case where the seller, a capture or a probe result suggests that the board uses the default address of one
third-party firmware family (the Chuanrenji FX3U-IE tree, version V8.8: 192.168.1.88, mask 255.255.255.0, gateway 192.168.1.1;
SOURCE for that tree only, `FX3U-IE-V8.8/Ethernet/W5500/w5500_conf.c:31-33`; UNKNOWN for this board). Paths here are inside the
third-party tree (not in this repo), cited by path:line and paraphrased.

- **192.168.1.88 lies inside the gantry subnet 192.168.1.0/24**, where 192.168.1.116 is a live controller and 192.168.1.106 is the
  machine PC. Unplug the machine network (pull the cable, and also disable the adapter). Use a direct cable from the bench laptop to
  the board. Give the laptop a static address that is not 192.168.1.116, 192.168.1.106 or 192.168.1.88.
- `MACHINE_ADDRESSES` refuses the machine's own addresses today. It does not hold 192.168.1.88, because that could be this
  board's own address. The planned `identify` mode is to print a warning when `--host` is 192.168.1.88. The existing modes do
  not warn, so apply this note by hand.
- A unit of that family with bit 0 of D7000 set is a TCP client: it dials its remote address by itself after boot, 192.168.1.99
  port 5000 by default (`Ethernet/Internet/tcp_demo.h:13`, `Ethernet/Internet/tcp_demo.c:210-223`,
  `Ethernet/W5500/w5500_conf.c:39-40`; SOURCE, V8.8 only). A board set up that way can try to open a connection on whatever
  network it finds. That is another reason the machine network stays unplugged.
- Do not run `connections` mode against this family while the machine's host software is connected to the PLC. That tree shares
  eight sockets and arms no keep-alive (`users/main.c:159-160`, commented out), so a slot left open by a vanished client may stay
  taken (SOURCE for the loop, INFERRED for the consequence). Keep `latency` at `--count 200` or less: every request costs a scan
  pass and a shared socket (INFERRED).
- Read-only is an intention, not a guarantee, for this family as for every other.

## Modes

All modes need `--host IP --confirm-all-disconnected`. Each saves `plc_probe_<mode>_<UTC time>.json` (never
replaces an older one) and a `.summary.txt` next to it, English then Persian. Add `--log PATH` to choose the name.
The JSON file is created **before** the run starts, so a bad path is found at once; if it cannot be created the tool
falls back to the system temp folder, and if nothing can be saved the whole result is printed on screen. The console
summary is printed before the files are saved.

| Mode | What it does |
|---|---|
| `discover` | TCP connect scan of 502, 5551, 6551, 5000, 5001, 1025, 8000, 9600 plus `--ports`. Frames go only to open ports that are 502, 5551 or 6551 (Modbus TCP and MC 1E, the ports of the clone class) or that you named with `--ports`; any other open default port is listed as "open but NOT probed", because it belongs to another protocol family (9600 is OMRON FINS). On each probed port, 15 read probes, one per **fresh** connection: Modbus FC03 (1 register at 0) and FC01 (8 coils at 0) with unit ids 1, 0, 255; MC 1E binary and ASCII, word D0 x1 and bit M0 x8, each **with** and **without** the trailing 00; MC 3E binary 0401 word D0 x1. Records hex, latency, whether the peer closed, any Modbus exception code. |
| `latency` | `--port P --frame NAME --count N --interval S`. Pass A sends N back-to-back reads, pass B sends N reads after random delays. Reports min, p50, p95, p99, max for each, and a scan-coupling verdict. |
| `connections` | `--port P --frame NAME --count K --hold S`. Opens connections 1..K one at a time, reads on all of them after each open (finds drops), holds them with periodic reads, then opens the (K+1)th. Reports how many were served, which one was refused, and which were dropped and when. |
| `udp-discover` | The same 15 probes as UDP datagrams to the same candidate ports (`--ports`, `--no-default-ports`). ICMP port unreachable ends that port. |

A fifth mode, `identify --family crj`, is specified under "Planned mode" below. **It is NOT BUILT.** The four modes above are all
there is today.

**For this board, only after the owner has enabled a Modbus TCP port:** `discover` and `udp-discover` are not run against it at all for now (see above), and `latency` and
`connections` go only to that port. Until then the tool is not used on the board, and first contact is the laptop's own connect test.

Frame names for `--frame` are the probe names in the JSON (for example `modbus-fc03-d0-u1`,
`mc1e-bin-word-d0-trailer`, `mc3e-bin-word-d0`). Use one that was `valid_reply` in discover.

Useful options: `--timeout`, `--connect-timeout`, `--settle` (pause before reconnecting; raise it if the board holds a
connection slot after you close), `--keep-going` (discover only, not advised), `--no-default-ports`, `--note`.

Exit codes: 0 finished, 2 refused or bad usage, 3 stopped early or saw a sign of trouble (read the log), 130 interrupted,
1 internal error (the log still holds what was gathered).

## What counts as a sign of trouble

discover stops everything at the first of these, and exits 3:

- After a probe, the board no longer accepts a TCP connection on a port that was open (it may have hung, restarted
  or hit a connection limit). The log records the outcome of the probe before it.
- A reply larger than 4096 bytes.

A close or a reset on a fresh connection is **recorded, not trouble**. Many stacks reply to any frame they do not
parse that way. Stopping on it would stop at the first foreign-protocol probe. If the board closes at once on
connect, nothing is sent to it at all.

## Planned mode: `identify --family crj` (NOT BUILT, NOT RUN)

**Status: a specification written before any code (docs first). NOT BUILT. It is built only after one of these triggers holds,
and not before:**

- a `discover` run finds TCP port 5000 open;
- the seller names the Chuanrenji lineage, or Modbus on port 5000, in writing;
- the chip marking is read as STM32F103.

What it is for: one third-party firmware family (the Chuanrenji FX3U-IE tree, version V8.8, called `crj` here) answers Modbus TCP
on port 5000 with unit id 1. That tree's image and pin map are REFUTED as this board's firmware, and whether the clone is a
derivative of the same code is UNKNOWN, leaning no (`docs/HARDWARE-FINDINGS.md` section 24). The mode collects evidence for and
against that one hypothesis. **It never decides identity.** Everything about the family below is V8.8 only, and nothing is said
about this board until a log says so. Replies marked HYPOTHESIS are what that tree would send, not something seen on any board.

Rules of the mode. Each must hold, and each is to be enforced in code when it is built:

- Same gates as every mode: `--confirm-all-disconnected` required, the `MACHINE_ADDRESSES` refusal, board alone, every output and
  motor disconnected, machine network unplugged, direct cable, banner printed.
- TCP port 5000 (`--port` defaults to 5000 in this mode, not 502). ONE connection. Modbus unit id 1 ONLY: that tree drops other
  unit ids silently, so units 0 and 255 would each cost a full timeout (SOURCE, `Ethernet/Internet/tcp_demo.c:55-59`).
- Strictly one outstanding request: send, wait for the reply or the timeout (at least 1.0 s), settle at least 0.5 s, then send the
  next. That tree reads one received chunk as one frame and drops a frame whose length field does not match the bytes received,
  so two requests glued together are both lost (SOURCE, `tcp_demo.c:44-49` and `142`).
- Log each probe before it is sent, as the other modes do. Stop at the first no reply, peer close, reset or oversized reply. One
  pass per run, no loops, no reconnect after the clean close.
- Wait at least 10 s after the board is powered. That is a bench margin, not a measured figure. That tree has a coded delay of
  2000 ms at the start of `main` (the real duration was not measured, because the delay is a clock-dependent loop) and a 1600 ms wait
  after the chip reset before its Ethernet code runs (SOURCE, `users/main.c:87`, `Ethernet/W5500/w5500_conf.c:270`); the total was not
  traced and no figure is stated for it.
- `--note` must carry the RUN/STOP switch position and whether the board was freshly booted in RUN, because in that tree a STOP
  clears the RAM copy of the network block (SOURCE, `users/PLC_Other.C:320-324`).
- No `connections` and no `latency` in this mode.

The five frames, in this order. Transaction id = frame index, unit 1, every one a read, quantities inside the tool caps
(`MAX_POINTS` 32, `MAX_BIT_POINTS` 64):

| # | Name | Request (hex) | Reply the V8.8 tree would send (HYPOTHESIS) |
|---|---|---|---|
| 1 | `crj-fc03-d0` | `00 01 00 00 00 06 01 03 10 00 00 01` (holding 4096 = D0, 1 word) | `00 01 00 00 00 05 01 03 02 hh ll`, value arbitrary. It only shows that unit 1 answers on 5000. No answer: stop. |
| 2 | `crj-fc03-d7000-block` | `00 02 00 00 00 06 01 03 2B 58 00 17` (holding 11096 = D7000, 23 words) | Header `00 02 00 00 00 31 01 03 2E` then 46 data bytes. Fresh boot in RUN, user-config flag clear: D7000 = 0x8000, D7001 = 5000, D7002 to D7005 = 192,168,1,88, D7006 to D7009 = 255,255,255,0, D7010 to D7013 = 192,168,1,1, D7014 to D7017 = 114,114,114,114, D7018 = 5000, D7019 to D7022 = 192,168,1,99 (layout `tcp_demo.h:11-44`, defaults `w5500_conf.c:31-40`, flag bits `tcp_demo.h:13`; D7000 is 0xC000 when the user-config flag is set). After a STOP since boot the block reads all zero while the sockets stay up: that is not evidence against the family. |
| 3 | `crj-fc01-run-byte` | `00 03 00 00 00 06 01 01 0F 00 00 08` (coils 3840 to 3847) | In steady RUN `00 03 00 00 00 04 01 01 01 09`. In that tree these eight coils are the run-state byte (`users/PLC_CONF.H:296-298` and `626-627`, `users/ladder.c:6316-6322`, `6557-6558`); the value 0x09 in RUN is INFERRED. The STOP value was not derived: log the byte and interpret nothing. |
| 4 | `crj-fc03-stale-d8000-win` | `00 04 00 00 00 06 01 03 07 01 00 01` (holding 1793, 1 word) | `00 04 00 00 00 05 01 03 02 00 00`. WEAK: any unused memory reads zero. That tree zeroes this array element on every pass (`users/ladder.c:6620`). A value 0x5EA8 or 0x5EF6 means a different map; log it. |
| 5 | `crj-fc03-unmapped-3073` | `00 05 00 00 00 06 01 03 0C 01 00 01` (holding 3073, 1 word) | Exactly 9 bytes `00 05 00 00 00 05 01 83 02`: exception 02 whose length field says 5 although only 3 bytes follow (`tcp_demo.c:61-86`, `MOD/modbus_slave.c:186-201`, code 02 `users/PLC_CONF.H:669`). A reply whose length field is 03 means fixed or different firmware. A normal data reply means a different map. |

Frame 5 goes last on purpose: a stack's error path may leave its transmit state odd (INFERRED from the reader's note, untested).

Allow-list (planned): exactly the five (function code, address, quantity) triples `(3, 4096, 1)`, `(3, 11096, 23)`,
`(1, 3840, 8)`, `(3, 1793, 1)`, `(3, 3073, 1)`, unit 1 only, enforced where frames are built for names that start with `crj-`.
There is no new send site. Reading X0 to X7 is deliberately not part of this mode: it is not identity evidence, and the input map belongs to a later wiring test.

**Result shape.** No `is_crj` boolean. Two lists, each entry tagged "family signature, not identity":

- `evidence_for`: unit 1 answered; D7000 block plausible (bit 15 set, port between 1 and 65535, octets at most 255, bit 0 clear);
  D7000 block equals the exact 23-word default tuple (family-specific); D7001 equals the port connected to; D7002 to D7005 equal the
  IP connected to; run byte value 0x09 (consistent with RUN); the exception quirk seen (9 bytes, length field not 3;
  family-specific); the stale window read zero (weak).
- `evidence_against`: unit 1 gave no reply; frame 5 returned data; frame 5 gave an exception with length field 3; frame 2 gave an
  exception (block not mapped); D7000 bit 15 clear although the port answered.

MAC, IP and port are WEAK signals (a W5500 sample-code origin shared with other products is INFERRED from memory, not in the tree)
and never count alone. Only the D7000 block layout and the exception-length quirk are family-specific.

**Generic reader tolerance (BUILT 2026-11-02 in `plc_probe.py`, covered by `TestExceptionLengthTolerance`; receive side only, safe on
any firmware).** `identify` itself stays NOT BUILT; this part does not depend on it. A 9-byte reply whose function code is the
request's with bit 7 set is a Modbus exception even when its length field is wrong. The reader classifies it as `protocol_error`
with the exception code and stops waiting for bytes that will never come. Every exception parse records `exception_code`, `unit`,
`mbap_length_field` and `mbap_length_mismatch` (length field not 3). Only a 9-byte frame whose length field is not 3 also carries
`note`, the text "exception length computed from the request on this stack (INFERRED here, SOURCE for the V8.8 family only)".
Every other short reply stays `unrecognised` and still waits out the idle gap. The cause is INFERRED for any board and SOURCE for
the V8.8 family only (`FX3U-IE-V8.8/Ethernet/Internet/tcp_demo.c:61-86`, `FX3U-IE-V8.8/MOD/modbus_slave.c:186-201`); nothing is said
about this board. The change adds no frame, no port and no send path, and `TOOL_VERSION` is unchanged because nothing has run on a
target. One older gap was closed in the same change: a normal reply of exactly 8 bytes (length field 2, the request's own function
code) used to raise an `IndexError` that ended the whole run, and is now classified `unrecognised` ("normal reply without a byte
count").

**Never sent by this mode:** any write function code (05, 06, 0F, 10, 16, 17); any other function code (07, 08, 11, MEI 2B); any
unit id other than 1; any address or quantity outside the allow-list; a second outstanding request, two requests in one segment, or
one request split across segments; MC 1E or 3E frames to port 5000; UDP; anything to a `MACHINE_ADDRESSES` host; a write to
D7000 to D7029 or to coils 3840 to 3847; flashing, erasing, or any serial or SWD access. Exit codes stay as above.

## Frame layout status

| Layout | Status |
|---|---|
| Modbus TCP | PDU CONFIRMED (Modbus Application Protocol V1.1b3). MBAP header INFERRED from a secondary source. "Address 0 is D0 and M0" is a GUESS from another maker's clone map. |
| MC 3E binary | CONFIRMED against the SLMP manual read example for the request-data body only (`01 04 01 00 64 00 00 90 08 00`). Header and length bytes are builder-generated. 3E on an FX3U-class board is a GUESS, probably wrong. |
| MC 1E binary | **UNVERIFIED** reconstruction from manual text fragments. It probably lacks a fixed trailing `00` after the points byte. That is why both variants are always tried and labelled `trailer` and `notrailer`. |
| MC 1E ASCII | **UNVERIFIED**, weaker still: the text form of the device code and of the trailer are guesses. |

Consequences: a `valid_reply` shows a protocol exists on that port. It does **not** validate the address map. A
silent 1E probe is inconclusive, not a "no". If only one trailer variant answers, that is evidence about the real
layout; keep the hex. The reply layouts (1E subheader with bit 7 set, 1-byte end code) are INFERRED too.

## Reading the latency result

If the board serves requests only at the end of its scan (period T), back-to-back requests wait about T every time
(at least 80 percent of replies within 25 percent of one value) while randomly delayed requests wait 0..T (median about
T/2). The tool compares the two passes and says `likely`, `not_evident` or `inconclusive`. This is a **heuristic**, not a measurement of the scan.
A median near 40 ms or 200 ms can instead be a TCP delayed-ACK or Nagle effect on the board. Treat it as a hint
and keep the histograms in the JSON. If `--frame` is a 1E variant that leaves a stray byte on the stream, later
requests fail and the pass aborts after 3 consecutive errors.

## Tests

```
cd <worktree> && python3 -I -m unittest discover -s head-plc/tools -p 'test_*.py' -v
```

Offline, loopback only: Modbus, MC 1E (both trailer rules), MC 3E, UDP, close-at-once, never-answers, connection
limit (refuse and evict), listener that dies. They also scan every frame the tool can build, and the source file,
to prove only read opcodes exist. All mock reply layouts are the author's model.

## Limits

No evidence from the real board exists yet. This tool will not tell you the pulse engine, the output state at
STOP or power-up, or the retention (the maker's documents leave those open too, and a chat line "same as Mitsubishi" is a claim, not a result). It is one step of gate G5
and nothing more. It is not a safety function: the standing residuals are unchanged (single-channel E-stop that needs a person, no external device monitoring, no guard
interlock, no enforced travel limit), and the PLC is an uncertified device with opaque firmware and unauthenticated Ethernet.

## Quick start in Persian (شروع سریع)

این بخش برای hamed است. جمله‌ها ساده و کامل نوشته شده‌اند.

**هشدار:** «فقط خواندن» یک قصد است، نه یک تضمین. فریمور برد مستندات ندارد. اولین اجرا را با احتیاط انجام دهید.

### ترتیب اولین تماس

از ارزان‌ترین گام شروع کنید. هر گام می‌تواند کار را زودتر تمام کند. هیچ گامی برد را به ماشین وصل نمی‌کند. کارت میز این ترتیب، کارت TI در `bench/BENCH-FA.md` است.

1. عکس ماکرو با برق خاموش. یک چراغ قوه جدا را خیلی کم‌زاویه کنار چیپ بزرگ نگه دارید (مثل PH-04). فلش گوشی فقط تلاش دوم است، اگر نوشته خوانا نشد، و اسم فایل باید `-flash` داشته باشد. از چیپ 48 پایه کنار RJ45، قطعه‌های SOIC-16 کنار هدرها، یک قطعه خروجی، پشت برد و خط تاریخ و نسخه کنار فلش‌های محور عکس بگیرید و خط‌کش کنارش بگذارید. نوشته روی چیپ بزرگ تعیین می‌کند که اصلاً خانواده‌ای از بیرون ممکن است یا نه.
2. پاسخ کتبی فروشنده به سؤال‌های 16 تا 26 (`docs/HEAD-PLC.md` بخش 8) و سؤال‌های پیگیری 27 تا 39 (بخش 8.2؛ اول 27 و 32 و 36). پاسخ شفاهی مدرک نیست. یک جمله کوتاه در چت که هیچ مقداری نمی‌گوید هم مدرک نیست. چت روز 2 نوامبر 2026 فقط «CHAT» است، نه اندازه‌گیری.
3. اولین برق و فقط تماشا. برد تنها روی منبع رومیزی (Part C) و لپ‌تاپ با کابل مستقیم. این ابزار را اجرا نکنید. چراغ‌های link و activity را ببینید، حداقل 10 ثانیه صبر کنید و فقط بسته‌ها را ضبط کنید. سیستم‌عامل لپ‌تاپ خودش چند بسته پس‌زمینه می‌فرستد. این کار ابزار ما نیست، ولی یادداشتش کنید. بعد از آن، باز هم بدون این ابزار: جدول ARP لپ‌تاپ را ببینید، یک بار ping بزنید (دفترچه نمی‌گوید برد جواب می‌دهد یا نه)، و با ابزار اتصال خود سیستم‌عامل فقط یک «اتصال خالی TCP» بدون هیچ داده‌ای به پورت‌های 5556 و 5551 بزنید و فوراً ببندید. برای مقایسه همین کار را با پورت‌های 502 و 5000 هم بکنید. بسته بودن 502 انتظار می‌رود، چون Modbus TCP فقط یک حالت سوکت است که باید اول روشن شود. هیچ بسته UDP نفرستید. بعد از اتصال چیزی نفرستید. بنویسید که اتصال پذیرفته شد، رد شد یا زمان تمام شد، و اینکه برد خودش اتصال را بست یا نه. برد ساکت یک نتیجه است، نه یک حکم: شاید آدرس عوض شده باشد، یا دفترچه مال این برد نباشد.
4. تست اتصال GX Works2 (مشروط). فقط وقتی فروشنده کتبی نقش پورت mini-DIN و پین‌های آن را گفته و کابل درست دارید. فقط روی لپ‌تاپ میز و فقط «Connection Test». بدون خواندن برنامه، بدون دانلود، بدون RUN و STOP از راه دور. نام نوع PLC را که GX نشان می‌دهد یادداشت کنید. مثال خود دفترچه نوع FX3U/FX3UC را می‌گوید (صفحه 74، DOC و ثابت‌نشده). هرگز کلمه عبور (keyword) نگذارید و هرگز آدرس یا تنظیم سوکت و سریال را از GX یا از هیچ ابزاری عوض نکنید. فقط ببینید آیا هنگام اتصال کلمه عبور می‌خواهد یا نه.
5. `discover` فعلاً برای این برد اجرا نمی‌شود (تغییر 2 نوامبر 2026). این دستور به پورت باز 502 یا 5551 یا 6551 بسته می‌فرستد. پورت 5551 حالا طبق مستندات یک سوکت باز با پروتکل پورت برنامه‌نویسی است و جواب آن به بسته بیگانه معلوم نیست. 15 بسته خواندن به آن می‌رسید. تا وقتی مرحله بعدی کد این پورت‌ها را «فقط اتصال» نکرده است، دستورهای `discover` و `udp-discover` را برای این برد اجرا نکنید و پورت‌های 5551 و 5556 و 5558 و 5559 را با `--ports` ندهید. این فقط یک قاعده روش کار است و ابزار تغییر نکرده است. توضیح بقیه این گام درباره بردی است که این برد نیست، یا درباره بعد: اگر فقط 5000 باز باشد، ابزار فقط یک بار وصل می‌شود و می‌بندد و چیزی نمی‌فرستد. گزینه `--ports 5000` را ننویسید.
6. `identify --family crj` (مشروط و هنوز ساخته نشده). فقط وقتی یکی از این‌ها برقرار است: پورت 5000 باز است، فروشنده نام Chuanrenji یا Modbus روی 5000 را کتبی گفته، یا چیپ STM32F103 است. تا ابزار ساخته نشده، این گام را «انجام نشد، ابزار ساخته نشده» بنویسید.

### پیش از شروع

1. یک لپ‌تاپ جداگانه بردارید. از کامپیوتر خود ماشین استفاده نکنید.
2. همه سیم‌های خروجی PLC را جدا کنید. موتورها، درایورها، سیم‌پیچ شیرها و سنسورها هم باید جدا باشند.
3. لپ‌تاپ را با یک کابل شبکه مستقیم به PLC وصل کنید. روتر و شبکه ماشین نباید در مسیر باشد.
4. آدرس IP برد را از فروشنده بپرسید. این ابزار آدرس را پیدا نمی‌کند. آدرس پیش‌فرض کارخانه طبق مستندات 192.168.0.150 است (DOC، روی این برد ثابت‌نشده).
5. آدرس IP لپ‌تاپ را دستی در همان زیرشبکه برد تنظیم کنید.
6. Python 3 باید نصب باشد. چیز دیگری لازم نیست.
7. وضعیت کلید RUN و STOP را یادداشت کنید و با گزینه `--note` در log بنویسید.

### اجرا

پوشه `head-plc/tools` را در ترمینال باز کنید. در همه دستورها به جای `192.168.77.18` آدرس واقعی برد را بنویسید.
این آدرس فقط یک مثال است و به ماشین مربوط نیست. آدرس‌های `192.168.1.116` و `192.168.2.116` مال بردهای خود ماشین هستند و ابزار آن‌ها را همیشه رد می‌کند.
پیش از اجرا کارت شبکه‌ای را که به شبکه ماشین وصل است غیرفعال کنید.
روی Windows به جای `python3` بنویسید `py -3`.

1. پیدا کردن پروتکل (برای برد جدید با آدرس 192.168.0.150 فعلاً اجرا نکنید، توضیح در بخش بعد):
   `python3 -I plc_probe.py discover --host 192.168.77.18 --confirm-all-disconnected`
2. اندازه‌گیری سرعت پاسخ، با پورت و فریمی که در مرحله اول پاسخ معتبر داد:
   `python3 -I plc_probe.py latency --host 192.168.77.18 --port 502 --frame modbus-fc03-d0-u1 --confirm-all-disconnected`
3. شمردن اتصال‌های همزمان:
   `python3 -I plc_probe.py connections --host 192.168.77.18 --port 502 --count 4 --confirm-all-disconnected`
4. آزمایش UDP:
   `python3 -I plc_probe.py udp-discover --host 192.168.77.18 --confirm-all-disconnected`

بدون گزینه `--confirm-all-disconnected` ابزار کار نمی‌کند. این گزینه یعنی شما مطمئن هستید که همه چیز از PLC جدا است.

### بعد از اجرا

- هر اجرا دو فایل می‌سازد: یک فایل log با پسوند json و یک فایل summary.txt.
- فایل summary.txt را با Notepad یا VS Code باز کنید. ترمینال Windows فارسی را درست نشان نمی‌دهد.
- هر دو فایل را برای پروژه بفرستید. چیزی را پاک یا ویرایش نکنید.
- پاسخ معتبر یعنی آن پروتکل روی آن پورت هست. این به معنی درست بودن نقشه آدرس‌ها نیست.
- اگر برای 1E هیچ پاسخی نیامد، نتیجه قطعی نیست، چون ساختار فریم 1E هنوز تأیید نشده است.
- اگر ابزار نوشت «نشانه مشکل دیده شد»، دست نگه دارید و دوباره اجرا نکنید. فایل log را برای پروژه بفرستید.

### آدرس پیش‌فرض مستند 192.168.0.150 (DOC، 2 نوامبر 2026)

این بخش از دفترچه و نقشه کارخانه آمده است. هیچ‌کدام روی برد دیده نشده است. جدول کامل در `docs/HARDWARE-FINDINGS.md` بخش 25.8 است.

- آدرس پیش‌فرض کارخانه 192.168.0.150 با ماسک 255.255.255.0 و روتر 192.168.0.1 است. این آدرس داخل همان زیرشبکه ZMC است. ZMC روی 192.168.0.11 است و کامپیوتر ماشین هم روی همین زیرشبکه آدرس دارد.
- پیش از اولین برق، کابل شبکه ماشین را از لپ‌تاپ بکشید و کارت شبکه ماشین را هم غیرفعال کنید. لپ‌تاپ فقط با یک کابل مستقیم به برد وصل باشد. روتر نباشد و برای لپ‌تاپ gateway ننویسید.
- آدرس لپ‌تاپ را دستی روی 192.168.0.x بگذارید و آن را روی 192.168.0.11 یا 192.168.0.106 یا 192.168.0.150 نگذارید. آدرس برد ممکن است عوض شده باشد، پس 150 یک فرض شروع است، نه یک واقعیت.
- فهرست آدرس‌های ممنوع ابزار عمداً 192.168.0.150 را ندارد، چون آدرس خود این برد است. ابزار هشدار نمی‌دهد. مراقبت با خودتان است.
- برد 8 سوکت دارد. سوکت‌های 4 و 5 باز هستند و روی TCP پورت 5556 و 5551 با پروتکل پورت برنامه‌نویسی کار می‌کنند. سوکت‌های 6 و 7 روی UDP پورت 5558 و 5559 باز هستند. سوکت‌های 0 تا 3 بسته‌اند. Modbus TCP فقط یک حالت سوکت است و پورت آن در دفترچه نیامده است. احراز هویتی توصیف نشده است.
- دفترچه نمی‌گوید این سوکت‌های باز چه چیزی را اجازه می‌دهند. نقشه کارخانه حتی می‌گوید برنامه از هر پورت ارتباطی قابل دانلود است. پس تا ثابت نشده، فرض کنید این سوکت‌ها می‌توانند برنامه یا نوشتن بپذیرند. به این پورت‌ها هیچ بسته‌ای نفرستید.
- اولین تماس فقط خواندن است و فقط با لپ‌تاپ تنها: چراغ‌ها، ARP، ping و اتصال خالی TCP بدون داده (گام 3). هیچ بسته، هیچ UDP و هیچ حالت probe. فرستادن هر بسته بعداً و جداگانه تصمیم گرفته می‌شود، اول در سند و بعد در عمل.
- دستورهای `latency` و `connections` هم بسته می‌فرستند. آن‌ها را فقط روی پورتی بزنید که خود مالک آن را پورت Modbus TCP کرده است، نه روی 5551 یا 5556 یا 5558 یا 5559.
- هرگز کلمه عبور (keyword) نگذارید. نوع قوی آن فقط با پاک کردن کامل حافظه باز می‌شود و برنامه را پاک می‌کند و شاید تنظیمات شبکه را هم. رشته ثابت کارخانه برای رمز خاص در هیچ جای این مخزن نوشته نشده است و نباید نوشته شود.
- آدرس و سوکت و تنظیم سریال را هرگز با این ابزار یا نرم‌افزار دیگر عوض نکنید. این کار فقط با خود مالک است، روی میز و با GX Works2 و روی برد تنها.
- آدرس 192.168.1.88 و پورت 5000 در بخش بعد مال یک خانواده دیگر (V8.8) است و فقط با همین نام می‌ماند. این دو را قاطی نکنید.

### نکته‌های ایمنی درباره آدرس 192.168.1.88

آدرس پیش‌فرض یک خانواده از PLCهای مشابه (V8.8)، 192.168.1.88 است. این آدرس داخل زیرشبکه برد گانتری ماشین (192.168.1.x) قرار دارد. اینکه برد شما این آدرس را دارد یا نه، هنوز مشخص نیست. از 2 نوامبر 2026 فرض کاری برای این برد همان آدرس مستند 192.168.0.150 است. نکته‌های این بخش فقط برای احتیاط هستند.

- پیش از اولین برق، کابل شبکه ماشین را از لپ‌تاپ جدا کنید. لپ‌تاپ فقط با یک کابل مستقیم به PLC وصل باشد.
- آدرس لپ‌تاپ را روی 192.168.1.116 یا 192.168.1.106 یا 192.168.1.88 نگذارید.
- فهرست آدرس‌های ممنوع ابزار آدرس‌های خود ماشین را دارد، مثل بردها و کامپیوتر ماشین، ولی 192.168.1.88 در آن نیست. پس ابزار جلوی شما را نمی‌گیرد و مراقبت با خودتان است.
- اگر برد در حالت کلاینت باشد، خودش بعد از روشن شدن به یک آدرس راه دور وصل می‌شود. پیش‌فرض آن در همان خانواده 192.168.1.99 پورت 5000 است. این هم یک دلیل است که شبکه ماشین نباید در مسیر باشد.
- فرمان `connections` را وقتی نرم‌افزار دیگری به PLC وصل است اجرا نکنید.
- در فرمان `latency` عدد `--count` را از 200 بیشتر نگیرید.

### حالت identify (هنوز ساخته نشده)

حالت `identify --family crj` هنوز وجود ندارد و اجرا نشده است. شرح آن در همین فایل در بخش «Planned mode» آمده است. تا وقتی ساخته نشده، دستوری با این نام ننویسید. یکی از سه شرط ساخت این حالت باید برقرار شود: پورت 5000 باز باشد، فروشنده نام این خانواده یا Modbus روی 5000 را کتبی بگوید، یا چیپ STM32F103 باشد. حتی اگر ساخته شود، نتیجه‌اش فقط «نشانه له» و «نشانه علیه» است و نمی‌گوید برد از این خانواده است.
