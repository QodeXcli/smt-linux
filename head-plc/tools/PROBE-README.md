# plc_probe: first-contact probe for the F3U48-30-16H clone PLC

**Status: NOT RUN ON THE TARGET.** The tool and its tests ran only against local loopback mock servers
written by the tool's author. No PLC and no GX Works2 existed where it was written. A passing test means
"the tool does what its author intended against a model", not "the board will answer". Parts that depend on
the clone's real behaviour are marked CLONE-DEPENDENT in the source.

Purpose: find out which Ethernet protocol the board speaks, before anything else is built on it. It records
what came back (hex), the latency and the connection behaviour. Nobody has those facts today. Evidence
background: `docs/HEAD-PLC.md`. Stdlib only. Written for Python 3.8 or newer, but it was only ever run on Python 3.13. Run with `python3 -I`.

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

## Before you run it

1. A separate laptop, not the machine PC. Nothing from the seller is installed on it.
2. Every output wire, motor, driver, valve coil and sensor is disconnected from the PLC.
3. The laptop is cabled straight to the PLC on its own NIC. No router, no machine network.
4. You know the board's IP address and have set the laptop NIC to the same subnet. The tool does not find IPs.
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
2. **Seller answers, in writing.** Questions 16 to 26 (`docs/HEAD-PLC.md` section 8). Send 16 first. A spoken answer is not evidence.
3. **Passive observation at first power.** Board alone on the bench supply (Part C), laptop on a direct cable, this tool NOT
   running. Watch the link and activity LEDs, wait at least 10 s and capture only. The laptop's own operating system still sends
   background packets (ARP and others). That is not this tool, but note it.
4. **GX Works2 connection test (conditional).** Only after the seller has stated in writing what the mini-DIN port is and its
   pinout, with the right cable, on the bench laptop only. The connection test only: no read of the program, no download, no
   remote RUN or STOP. Record the PLC type name GX shows.
5. **`discover`, unchanged.** It sends frames only to an open port that is 502, 5551 or 6551 (or one you name with `--ports`).
   If only 5000 is open, nothing is sent to it: the scan makes one connect and closes it, so an open 5000 is scan-only. Do not
   add `--ports 5000` for this board: `discover` would send it MC frames and units 0 and 255 (PROPOSAL, not a measured hazard).
6. **`identify --family crj` (conditional, NOT BUILT).** Only if a trigger holds. See "Planned mode" below.

## The family default address 192.168.1.88 is inside the gantry subnet

A note for the case where the seller, a capture or a probe result suggests that the board uses the default address of one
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
STOP or power-up, or the retention. It is one step of gate G5 and nothing more. It is not a safety function.

## Quick start in Persian (شروع سریع)

این بخش برای hamed است. جمله‌ها ساده و کامل نوشته شده‌اند.

**هشدار:** «فقط خواندن» یک قصد است، نه یک تضمین. فریمور برد مستندات ندارد. اولین اجرا را با احتیاط انجام دهید.

### ترتیب اولین تماس

از ارزان‌ترین گام شروع کنید. هر گام می‌تواند کار را زودتر تمام کند. هیچ گامی برد را به ماشین وصل نمی‌کند. کارت میز این ترتیب، کارت TI در `bench/BENCH-FA.md` است.

1. عکس ماکرو با برق خاموش. یک چراغ قوه جدا را خیلی کم‌زاویه کنار چیپ بزرگ نگه دارید (مثل PH-04). فلش گوشی فقط تلاش دوم است، اگر نوشته خوانا نشد، و اسم فایل باید `-flash` داشته باشد. از چیپ 48 پایه کنار RJ45، قطعه‌های SOIC-16 کنار هدرها، یک قطعه خروجی، پشت برد و خط تاریخ و نسخه کنار فلش‌های محور عکس بگیرید و خط‌کش کنارش بگذارید. نوشته روی چیپ بزرگ تعیین می‌کند که اصلاً خانواده‌ای از بیرون ممکن است یا نه.
2. پاسخ کتبی فروشنده به سؤال‌های 16 تا 26 (`docs/HEAD-PLC.md` بخش 8). اول فقط سؤال 16 را بفرستید. پاسخ شفاهی مدرک نیست.
3. اولین برق و فقط تماشا. برد تنها روی منبع رومیزی (Part C) و لپ‌تاپ با کابل مستقیم. این ابزار را اجرا نکنید. چراغ‌های link و activity را ببینید، حداقل 10 ثانیه صبر کنید و فقط بسته‌ها را ضبط کنید. سیستم‌عامل لپ‌تاپ خودش چند بسته پس‌زمینه می‌فرستد. این کار ابزار ما نیست، ولی یادداشتش کنید.
4. تست اتصال GX Works2 (مشروط). فقط وقتی فروشنده کتبی نقش پورت mini-DIN و پین‌های آن را گفته و کابل درست دارید. فقط روی لپ‌تاپ میز و فقط «Connection Test». بدون خواندن برنامه، بدون دانلود، بدون RUN و STOP از راه دور. نام نوع PLC را که GX نشان می‌دهد یادداشت کنید.
5. `discover` بدون تغییر. فقط به پورت باز 502 یا 5551 یا 6551 بسته می‌فرستد. اگر فقط 5000 باز باشد، ابزار فقط یک بار وصل می‌شود و می‌بندد و چیزی نمی‌فرستد. گزینه `--ports 5000` را برای این برد ننویسید.
6. `identify --family crj` (مشروط و هنوز ساخته نشده). فقط وقتی یکی از این‌ها برقرار است: پورت 5000 باز است، فروشنده نام Chuanrenji یا Modbus روی 5000 را کتبی گفته، یا چیپ STM32F103 است. تا ابزار ساخته نشده، این گام را «انجام نشد، ابزار ساخته نشده» بنویسید.

### پیش از شروع

1. یک لپ‌تاپ جداگانه بردارید. از کامپیوتر خود ماشین استفاده نکنید.
2. همه سیم‌های خروجی PLC را جدا کنید. موتورها، درایورها، سیم‌پیچ شیرها و سنسورها هم باید جدا باشند.
3. لپ‌تاپ را با یک کابل شبکه مستقیم به PLC وصل کنید. روتر و شبکه ماشین نباید در مسیر باشد.
4. آدرس IP برد را از فروشنده بپرسید. این ابزار آدرس را پیدا نمی‌کند.
5. آدرس IP لپ‌تاپ را دستی در همان زیرشبکه برد تنظیم کنید.
6. Python 3 باید نصب باشد. چیز دیگری لازم نیست.
7. وضعیت کلید RUN و STOP را یادداشت کنید و با گزینه `--note` در log بنویسید.

### اجرا

پوشه `head-plc/tools` را در ترمینال باز کنید. در همه دستورها به جای `192.168.77.18` آدرس واقعی برد را بنویسید.
این آدرس فقط یک مثال است و به ماشین مربوط نیست. آدرس‌های `192.168.1.116` و `192.168.2.116` مال بردهای خود ماشین هستند و ابزار آن‌ها را همیشه رد می‌کند.
پیش از اجرا کارت شبکه‌ای را که به شبکه ماشین وصل است غیرفعال کنید.
روی Windows به جای `python3` بنویسید `py -3`.

1. پیدا کردن پروتکل:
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

### نکته‌های ایمنی درباره آدرس 192.168.1.88

آدرس پیش‌فرض یک خانواده از PLCهای مشابه، 192.168.1.88 است. این آدرس داخل زیرشبکه برد گانتری ماشین (192.168.1.x) قرار دارد. اینکه برد شما این آدرس را دارد یا نه، هنوز مشخص نیست. نکته‌ها برای احتیاط هستند.

- پیش از اولین برق، کابل شبکه ماشین را از لپ‌تاپ جدا کنید. لپ‌تاپ فقط با یک کابل مستقیم به PLC وصل باشد.
- آدرس لپ‌تاپ را روی 192.168.1.116 یا 192.168.1.106 یا 192.168.1.88 نگذارید.
- فهرست آدرس‌های ممنوع ابزار آدرس‌های خود ماشین را دارد، مثل بردها و کامپیوتر ماشین، ولی 192.168.1.88 در آن نیست. پس ابزار جلوی شما را نمی‌گیرد و مراقبت با خودتان است.
- اگر برد در حالت کلاینت باشد، خودش بعد از روشن شدن به یک آدرس راه دور وصل می‌شود. پیش‌فرض آن در همان خانواده 192.168.1.99 پورت 5000 است. این هم یک دلیل است که شبکه ماشین نباید در مسیر باشد.
- فرمان `connections` را وقتی نرم‌افزار دیگری به PLC وصل است اجرا نکنید.
- در فرمان `latency` عدد `--count` را از 200 بیشتر نگیرید.

### حالت identify (هنوز ساخته نشده)

حالت `identify --family crj` هنوز وجود ندارد و اجرا نشده است. شرح آن در همین فایل در بخش «Planned mode» آمده است. تا وقتی ساخته نشده، دستوری با این نام ننویسید. یکی از سه شرط ساخت این حالت باید برقرار شود: پورت 5000 باز باشد، فروشنده نام این خانواده یا Modbus روی 5000 را کتبی بگوید، یا چیپ STM32F103 باشد. حتی اگر ساخته شود، نتیجه‌اش فقط «نشانه له» و «نشانه علیه» است و نمی‌گوید برد از این خانواده است.
