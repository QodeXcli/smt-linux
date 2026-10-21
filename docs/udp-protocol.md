# UDP control protocol — decoded from `DSznkj12T.exe`

Method: pure-Python IL extraction of the host application (`tools/il_extract.py`,
no external deps), cross-checked against the PDB method names and the firmware
findings in `firmware-findings.md`. Confidence is marked per finding, same scale as
`firmware-findings.md`: **Established** = read directly off the IL. **Strong
inference** = the IL constrains it but does not state it. **Open** = needs the pcap
or the running machine.

This document is the transport-layer counterpart to `firmware-findings.md §1`
("the link is UDP, not RS-232"). It supersedes the `0xAA55 … 0x0D0A` binary framing
described in `legacy-system-report.md §2` **for the host link** — see finding 2.

---

## 1. Two controllers, one command port each — 1000 and 2000

> **Corrected 2026-09-12 (owner).** This section used to read "two UDP destination
> ports", which quietly implied *one* controller answering on both. There are **two
> separate boards on two separate subnets**:
>
> | board | address:port | owns |
> |---|---|---|
> | gantry | `192.168.1.116:1000` | X, Y (and, per the owner, probably the conveyor rails) |
> | head | `192.168.2.116:2000` | Z, R, the vacuum / purge valves, the feeders |
>
> The evidence was in this very section and we read past it: each helper below calls
> `IPAddress.Parse` on **its own** decrypted literal, not on a shared field. Two helpers,
> two IP parses, two boards. Reading it as one controller with two ports is what made
> `UdpLink` hold a single address and send every `z` datagram at the gantry board — see
> `smt_link::udp`, where [`Axis::controller`] now routes by board.
>
> Consequence for the remaining capture work: the port-2000 capture named throughout this
> document must be taken against **`192.168.2.116`**, not `192.168.1.116`. A filter of
> `host 192.168.1.116` will never show it.

**Established.** The application has two near-identical send helpers on
`Form1.DSznkj12T` (obfuscated names `GndrwGNhW`, `USOecAvZC`; PDB: `sendxy`,
`sendza`). Each one:

```
this.buf = Encoding.ASCII.GetBytes(arg)          // arg is a string
ip       = IPAddress.Parse(<decrypted string>)   // THIS helper's own controller IP,
                                                 // obfuscated literal — the two helpers
                                                 // decrypt DIFFERENT addresses
ep       = new IPEndPoint(ip, PORT)              // PORT = 1000 or 2000
udp      = new UdpClient()                        // fresh socket, ephemeral source port
udp.Send(this.buf, this.buf.Length, ep)           // ONE datagram, whole buffer
```

| helper | PDB name | dest port | call sites | methods using it |
|---|---|---|---|---|
| `GndrwGNhW` | `sendxy` (inferred) | **1000** | 436 | 104 |
| `USOecAvZC` | `sendza` (inferred) | **2000** | 311 | 54 |

33 methods call **both** — a full move emits an XY-class command on 1000 and a
Z/angle-class command on 2000. Mapping `sendxy`→1000 / `sendza`→2000 is **strong
inference** (call-site dominance + PDB names), not proven from the IL alone; the
pcap confirms it directly (jog X vs jog Z → which port lights up).

The controller IP is stored as an obfuscated (ConfuserEx-encrypted) string literal,
not plaintext, so it is not readable from the binary — but `firmware-findings.md §1`
already established it from the firmware: controller **192.168.1.116**, PC
**192.168.1.106**.

## 2. Payload is ASCII text — there is NO `0xAA55` binary frame on this link

**Established.** Both senders build the datagram with
`System.Text.Encoding.ASCII.GetBytes(string)`, and the receiver (finding 4) reads it
back with `Encoding.ASCII.GetString`. The command is a **printable ASCII string**.
The `0xAA55` header / `0x0D0A` trailer / 1-byte-checksum framing in
`legacy-system-report.md` was the RS-232-era model and does **not** describe the UDP
payload. Expect to read commands as text in Wireshark's ASCII pane.

> Consequence for the rewrite: the transport type in `smt-contract` must model an
> **ASCII line/command protocol over UDP datagrams**, not a binary framed protocol.
> `SerialLinkProof` was already flagged wrong in `firmware-findings.md §1`; the
> checksum/trailer assumption goes with it unless the pcap shows a text checksum
> field (some of these controllers append e.g. a trailing digit or `\r`).

## 3. One datagram per command

**Established.** Each `sendxy`/`sendza` call performs exactly one `UdpClient.Send`
of the entire buffer. Commands are not fragmented across datagrams at the
application layer, and there is no length-prefix streaming. One command = one UDP
datagram.

## 4. Responses are ASCII too, marshalled to the UI thread

**Established.** The receive method (`MKPouAovA`; PDB: `Receive`) does:

```
data = this.rxUdp.Receive(ref remoteEP)      // rxUdp bound in Form init (finding 5)
s    = Encoding.ASCII.GetString(data)
if (s == <decrypted sentinel>) s = ""        // ignore a keep-alive/ack sentinel
else this.Invoke(new delegate(LO8w1fPOU), s) // hand the string to a UI handler
...
if (this.errFlag == 1) MessageBox.Show(<decrypted error text>)  // error path
```

So the controller→PC direction is also ASCII strings, dispatched by content. There
is a distinguished sentinel string (encrypted, unknown text) treated as "nothing to
report". PDB also lists `Receivesj`, `recv`, `receivep` — additional receive paths,
likely one per response class.

## 5. Coordinate encoding: `round(mm × steps_per_mm)` as an ASCII decimal integer

**Strong inference.** Across the 158 send-caller methods, the value formatting is
dominated by **`Int32.ToString` (482 sites)** and `Object.ToString` (711), with
`Double.ToString` used far less (84). The floating constants that feed the send
strings are saturated with rounding terms — `+0.5` (338×), `-0.5` (336×), `0.0`
(1131×) — and with angle values `90 / 180 / 270 / 45 / 135 / 225 / 315 / 360`.

That is the exact signature of:

```
wire_value = (int)(mm * steps_per_mm + (mm >= 0 ? 0.5 : -0.5))   // round half away from 0
command    = PREFIX + wire_value.ToString()                       // ASCII decimal
```

i.e. the number on the wire is an **integer step count**, emitted as ASCII decimal —
not an `f32`, not fixed-point, not raw mm. Angles are handled in **degrees**
(the 90/180/270 constants), probably with their own steps-per-degree factor for R.

This resolves the "is it f32 / fixed-point / step count?" question from
`measurement-protocol.md §1` at the *format* level: **it's ASCII decimal integer.**
The one remaining unknown is the scale factor, and the 10 / 20 / 100 mm jog capture
is designed to read it directly (see §7).

---

## 6. What the capture must still pin down (all Open, all read straight from ASCII)

| # | question | how the pcap answers it |
|---|---|---|
| 6.1 | exact command **prefix letters** per axis/action | ASCII pane: jog X, read the literal string; repeat per axis. Strings are encrypted in the binary, plaintext on the wire. |
| 6.2 | `steps_per_mm` for X, Y, Z (and steps/deg for R) | §7 — the 10/20/100 ratio |
| 6.3 | sign convention | the `−10 mm` jog: does the integer go negative, or a direction flag flip? |
| 6.4 | ~~which port is X/Y vs Z/R~~ | **Closed 2026-09-12**: X/Y on `192.168.1.116:1000`, Z/R on `192.168.2.116:2000` — two boards, owner-confirmed |
| 6.5 | does a command carry a **checksum / terminator** (`\r`, trailing digit) | look at the tail bytes of each datagram |
| 6.6 | PC **listen port** + status cadence | the `00_idle` capture: controller→PC datagrams, their dst port and rate |
| 6.7 | is each field separate, or one packed string (e.g. `"X10Y20"`) | inspect a combined move (pick-place cycle) |

## 7. Reading `steps_per_mm` from the 10/20/100 jog capture

For a single axis, pull the integer `N` out of the ASCII command for each jog:

| jog | expected wire integer | check |
|---|---|---|
| +10.00 mm | `N10` | |
| +20.00 mm | `N20` | `N20 ≈ 2 × N10` |
| +100.00 mm | `N100` | `N100 ≈ 10 × N10` |
| −10.00 mm | `−N10` (or dir flag) | sign convention |

If the three scale 1 : 2 : 10 within rounding, the encoding is confirmed linear and
`steps_per_mm = N10 / 10`. If they do **not** scale linearly, the value is not a
plain step count and this finding (§5) needs revisiting — that is exactly why the
three distances are captured.

`tools/udp_parse.py` extracts the per-datagram ASCII automatically from
`capture.pcapng`; feed it the ground-truth distances and it prints the ratio.

---

## SAFETY

Unchanged from `firmware-findings.md`: no vacuum sensing in the signal path. During the
§1 packet capture the machine moves under software control; the E-stop is the only stop
that does not depend on that software — keep it in reach and stay out of the gantry
envelope while jogging.

---

## 8. Firmware-side confirmation — independent of the capture

Method: `tools/fw_ascii.py` over `fw.bin` (Intel-HEX `Template.hex` → flat image),
linear Thumb-2 sweep with capstone. Linear sweep over a code+data image yields some
spurious `cmp` immediates, so only coherent, aligned instruction sequences are taken
as signal. This corroborates findings 2 and 5 from the controller side, with no pcap.

**8.1 The firmware parses ASCII numeric strings. Established.**
`0x08000992`–`0x080009AC` is a `strtol`-style ASCII-char→value converter:

```
08000992  cmp   r0, #0x3a        ; char > '9' ?
08000994  bhs   #0x8000998
08000996  subs  r0, #0x30        ; decimal digit  -> value = c - '0'
08000998  bic   r2, r0, #0x20    ; toupper (clear bit 5)
0800099C  cmp   r2, #0x41        ; >= 'A' ?
080009A0  sub.w r0, r2, #0x37    ; hex letter     -> value = c - 0x37  (A=10)
080009A4  cmp   r0, r1           ; value < base ?
080009A8  mov.w r0, #-1          ; invalid -> -1
080009AC  bx    lr
```

A controller that received a *binary* coordinate would not convert ASCII characters
to numbers. This is the receive-side mirror of the host's `Int32.ToString` (finding 5).

**8.2 There is no `0xAA55` frame anywhere in the firmware. Established.**
Across the whole image: byte pairs `AA 55` = 0, `55 AA` = 0, `0D 0A` (the claimed
CRLF trailer) = 0, `u32 0x0000AA55` = 0, and `cmp #0xAA` = **0 sites**. `0xAA`
occurs as a stray byte only 27× and never adjacent to `0x55`. And — to the same
standard as the ADC analysis in `firmware-findings.md §2`, which noted that
`MOVW`/`MOVT`-built constants do not appear as contiguous bytes — a scan of every
`MOVW`/`MOVT` immediate for `0xAA55`/`0x55AA` also returns **0**. So the constant is
absent whether it would be spelled as bytes, a word literal, a `cmp` immediate, or a
`MOVW`/`MOVT` pair. The `legacy-system-report.md §2` binary framing is refuted on the
controller as well as the host — it was RS-232-era, and this firmware is UDP/Ethernet
(`firmware-findings.md §1`).

**8.3 ASCII command-letter dispatch exists. Established (structure) / Open (grammar).**
The two `cmp #0x55` sites are not a header check — they sit in consecutive-value
dispatch chains, e.g. at `0x080074D8`:

```
080074D8  cmp r0, #0x54  ; 'T'   beq ...
080074DC  cmp r0, #0x55  ; 'U'   beq ...
080074E0  cmp r0, #0x56  ; 'V'   beq ...
```

i.e. a received byte switched against ASCII command letters. A wider (partly
misaligned) sweep shows an uppercase dispatch table including the axis letters **X**
and **Z**; the exact set is left to the capture rather than trusted from an unaligned
sweep.

**8.4 There are two ASCII consumers in this image; only one drives the machine.**
A naive "UDP is the only host link, so this must be the UDP path" elimination does
**not** close, because `firmware-findings.md` line 38 already records a second live
consumer: `USART1` (IRQ 37), role unconfirmed. And indeed the `USART1` IRQ handler
at `0x08003A50` is a plain **echo console** — read `USART1->DR`
(`USART_ReceiveData`), echo the byte straight back (`USART_SendData`), wait for TXE,
repeat. A hex-capable `strtol` plus consecutive-letter dispatch is exactly what such
a serial console looks like, so §8.1/§8.3 on their own do **not** prove the UDP path.

What separates them is the **data sink**: the letter-dispatch function
(`0x08006322`) writes **GPIOA/B/C/E/F/G and TIM9/TIM10** — the direction/enable
lines and the step-pulse counters of `firmware-findings.md §3`. It *actuates the
machine*. The `USART1` echo handler drives none of that and never calls it. So the
ASCII interpreter that moves the motors is a **different** routine from the serial
console, and motion commands are what the host sends over UDP.

Confidence: that the motion-command interpreter is ASCII, letter-dispatched, and
un-framed — **Established**. That it is fed specifically from the ETH/UDP RX buffer —
**Strong inference** (it drives the machine, and the machine is commanded from the
host over UDP), **not** a completed data-flow trace from the ETH DMA descriptors to
`0x08006322`. Closing that last link is a tracing job, or falls out of the capture.

**Net (graded):**
- UDP payload is ASCII — **Established from the host side** (`Encoding.ASCII.GetBytes`
  → `UdpClient.Send` to `:1000`/`:2000`); it needs no firmware argument.
- No `0xAA55` framing on the controller — **Established** (bytes / word / `cmp` /
  `MOVW`-`MOVT` all zero). This is the finding that refutes the `smt-protocol` premise.
- The firmware's ASCII machinery is the *UDP* consumer specifically — **Strong
  inference**, not proven by trace; a serial-console alternative exists (`USART1`) but
  does not drive motion.

The capture remains needed for the exact command letters, sign convention, and
`steps_per_mm` — and, if wanted, it also settles §8.4 by showing the very bytes the
host emits arriving and moving the axis.

---

## 9. Live capture confirmation — X jogs (2026-09-07)

Capture `captures/01_x_jogs.pcap` (Wireshark on the PC's `192.168.1.x` NIC, filter
`host 192.168.1.116`). Jogged X +10, +20, +100 mm and −10 mm. Decoded with
`tools/udp_parse.py`. This turns the strong-inferences of §1/§5/§6 into **measured
fact**, and answers the last open questions.

### 9.1 Command grammar — confirmed

Every X jog is one ASCII datagram to `192.168.1.116:1000`:

| jog | datagram payload | numeric field |
|---|---|---|
| X +10 mm | `001000x` | 1000 |
| X +20 mm | `002000x` | 2000 |
| X +100 mm | `0010000x` | 10000 |
| X −10 mm | `00-1000x` | −1000 |

Grammar: **`[2-char command][signed ASCII integer][axis letter]`**
- command prefix `00` = relative jog (a combined move `20-36x158y` was also seen —
  prefix `20`, carrying both `x` and `y` fields in one datagram, so one command may
  address multiple axes).
- value = **ASCII decimal integer**, sign as a literal `-` (not a flag). Confirms §5:
  not f32, not binary fixed-point.
- axis letter is **lower-case** (`x`, `y`; expect `z`, and an R letter on port 2000).

### 9.2 Scale — confirmed: **`steps_per_mm = 100`** (wire unit = 0.01 mm)

`1000 : 2000 : 10000` for `10 : 20 : 100` mm is an exact `1 : 2 : 10`, no rounding
residue. The wire value is simply the on-screen millimetre reading ×100 — i.e. the
displayed `10.00` sent as `1000`, unit **0.01 mm**. Sign convention: negative distance
→ leading `-`.

### 9.3 PC listen port and telemetry — confirmed

The controller replies **from its port 1000 to the PC on port 6666** (answers §6.6:
the PC listens on **6666**). Two response shapes:
- **short markers** — one ASCII char: `k`, `d`, `f`, or axis+dir tokens `x+`, `y+`.
- **live position stream** — 58-byte datagrams, ASCII CSV null-padded, at ~45 Hz
  while moving:
  ```
  x,<X position>,<Y position>,s,<NUL padding to 58 bytes>
  e.g.  x,90,421,s   x,182,421,s   …   x,917,421,s      (X climbing, Y=421 fixed)
        x,-36..,158..,s                                  (both axes moving, diagonal)
  ```
  Both positions are in the same **0.01 mm** unit as the commands. So full live X/Y
  position feedback is available for free — useful for the rewrite's `AxisProof`.

### 9.4 What this closes

- §1 port map: **`x`/`y` jogs go to port 1000** — confirmed (`sendxy`→1000). Z/R
  (port 2000, `sendza`) still need one small capture.
- §5 encoding: ASCII decimal integer, `steps_per_mm = 100` — **confirmed, no longer
  inference.**
- §6.1 command letters (`x`,`y`), §6.2 scale, §6.3 sign, §6.6 PC port (6666) — all
  **answered.** Still open: Z/R letters and their `steps_per_(mm|deg)`, and the `s`
  status field's full meaning.

Note: the operator saw an on-screen error mid-sequence and re-homed, but the command
datagrams captured are clean — the numeric fields are exactly mm×100 regardless of
whether each move physically completed.

### 9.5 Manual Y/Z/R jog — observations (captures `151`, `180 degree`)

- **Y confirmed** (via `que`/`fron` buttons): letter `y`, same scale (1 mm→`100`,
  5 mm→`500`, −1 mm→`-100`), port 1000. So X and Y are both `[00][mm×100][x|y]`,
  100 units/mm, port 1000.
- **Manual R rotation** (`A+`/`A-`): the nozzle physically rotates, but the commands
  are a **different class** — fixed sequences `10188q`/`10188k` and
  `10186q,10187k,10190q,WW` on port 1000, **byte-identical across presses** (not an
  angle value), and they trigger **no** `:6666` position stream. The manual R jog
  therefore does **not** expose a degrees→units scale.
- **Manual Z jog** (`up`/`decli`): emitted **no** datagrams — inert from this screen.
- **Port 2000 (`sendza`) never observed** in any capture. The assembly references it,
  but every operation captured so far (X/Y/R jog, vacuum) uses port **1000**. The
  `sendxy`→1000 / `sendza`→2000 split from §1 is thus only half-confirmed: 1000 is
  the working command port; 2000 has not been seen on the wire.

**Consequence:** Z depth-scale and R angle-scale must be read from a **pick-place /
test-place** command (the software emits absolute Z and absolute angle with clean
values there, as it does for X/Y), not from the manual jog buttons. X/Y — the two
placement axes — are fully decoded; Z/R scales remain open pending a placement capture.

### 9.6 Z (inferred) and rail-width (confirmed shape)

**Z — inferred, not captured.** The manual Z jog buttons emit nothing from the main
screen (§9.5), so Z was not seen on the wire. But every `00`-prefix axis captured (X,
Y) uses the identical grammar and the same 0.01 mm unit, so Z is recorded as:
`00` + signed(mm × 100) + `z`, `steps_per_mm = 100`. Confidence: **inference from the
X/Y family**, not fact. `smt_link::udp::Axis::Z` carries this, flagged; confirm it from
a pick-place before trusting a real Z move.

**Rail-width (conveyor) — command shape confirmed, mapping open.** Capture `size`
showed the rail axis on port 1000 with a *different* command class: `10` + signed(units)
+ `B` (`1012800B` / `10-12800B` = a ±12800-unit ≈ ±128.00 mm open/close). Encoded by
`smt_link::udp::encode_rail`. What is **not** decoded is the board-size → rail-width
mapping — only one stroke magnitude was captured; a sweep of different board sizes is
needed to pin it. The controller also emits a 2-char `CA`/`Ca` marker to :6666 (likely
clamp/rail status).

**R — still open.** Manual R jog uses a fixed, non-scalable command class (`10188q`
etc., §9.5). Its angle→unit scale needs a real pick-place capture and is left unknown.

Confirmed-vs-inferred summary:

| axis | letter | prefix | scale | source |
|---|---|---|---|---|
| X | `x` | `00` | 100 units/mm | **captured** |
| Y | `y` | `00` | 100 units/mm | **captured** |
| Z | `z` | `00` | 100 units/mm | inferred from X/Y |
| rail | `B` | `10` | unit 0.01 mm; size-map unknown | shape captured |
| R | ? | ? | ? | open |

---

## 10. Command grammar recovered statically from the host (`tools/il_grammar.py`)

Offline work (no machine needed): the host builds every command as an ASCII string —
a **2-char command code + a signed integer + one or more axis/field letters**,
concatenated and handed to `sendxy` (:1000) or `sendza` (:2000). Every code/letter is a
ConfuserEx-encrypted string literal, read only as an opaque *string id* (`A ^ B` from
the decrypt idiom). Text is pinned only by **correlating with captured commands**.

### 10.1 What the source confirms (structure) and pins (text)

Anchored by captures `20-36x158y` and `00100y`:

| string id | text | how |
|---|---|---|
| `0x291a` | `"00"` | jog/move code — dominant prefix, matches `00100y` |
| `0x26dc` | `"20"` | combined-move code, from `20-36x158y` |
| `0x2398` | `"x"` | X letter |
| `0x26e4` | `"y"` | Y letter |

⚠ **These four ids are specific to the build they were read from, and do not transfer.**
The copy recovered on 2026-09-12 holds all four *values*, at different offsets, with
inconsistent deltas — see §10.4. An id is evidence about one binary; the *text* it pins is
evidence about the wire, because it was correlated with a capture. Only the second kind
survives a rebuild.

- **All motion commands share one shape:** `<code><signed int><letter(s)>`, ASCII,
  built by `String.Concat`. This matches every captured command (jog, rail, combined).
- **Combined move** appears cleanly (4 callers): `"20" N "x" N "y"` — one datagram
  carrying both X and Y, i.e. `"20"+X+"x"+Y+"y"`.
- **Port 2000 (`sendza`) reuses the same `"00"` family**, e.g. `"00" N <letter>` and
  `"00" N <letter1> <letter2>` (a value plus two trailing letters — a Z+angle pair).
  Complex callers pack several `"00"`-prefixed axis fields into one datagram (a full
  move). **This structurally confirms the Z inference** (`00<v>z`) and shows R/angle as
  distinct letters on :2000.

### 10.2 The hard wall (why the rest needs a capture, not more static work)

Every code/letter **not** present in a capture — the Z letter, the R/angle letter, the
`:2000` command codes, the vacuum/blow/home codes — is a ConfuserEx-encrypted literal.
The decryptor is a 329-case control-flow-flattened routine over an AES/deflate resource
(§ the earlier decryptor analysis); it cannot be run here (no .NET runtime) and is not
crackable by static inspection. **Both halves of that sentence were wrong, in different
ways — see §10.4.** So the exact `:2000` letters are recoverable by:
1. **Running the decryptor** — see §10.3. "Cannot be run here" was true of *this analysis
   environment*, not of the problem.
2. a **port-2000 capture** (a real pick-place — the machine emits them in plaintext), or
3. the **vendor's protocol document**.

### 10.3 Running the decryptor is now possible (2026-09-12)

The wall above was stated as "cannot be run here (no .NET runtime)". That was a fact about
the machine this analysis ran on, and it stopped being the binding constraint the moment
the machine's own host became a Linux box: `mono-complete` installs from Ubuntu's
repositories, and a ConfuserEx string decryptor is an ordinary managed method. Given the
assembly, the routine can be **executed** against each string id — `de4dot`, or a short
harness that reflects the method out and calls it — and every `:2000` letter and code
falls out at once, offline, with the machine untouched.

⚠ The catch was custody, not capability: the vendor host was wiped on 2026-09-12, so this
route needed a surviving copy of the assembly. **One was found the same day** — a
`DSznkj12T.exe` on the owner's laptop (2 600 960 bytes, md5 `06f8bc8f5616bac5e73fb4cee38bc768`).
It is a *different build* of the same application (§10.4), which changes what it can and
cannot settle. The assembly itself never enters this repository: vendor code, same rule as
`Template.hex`. Neither does the raw 3 766-string dump — §10.5 carries the protocol-relevant
subset, which is what this project needs and no more.

The lesson worth keeping: "cannot be run **here**" is a statement about a room, and it
should never have been filed next to "not crackable by static inspection", which is a
statement about the problem. They are different kinds of wall and only one of them moved.

Static analysis has now given everything it can: the grammar's *shape* is fully known
and the *text* is known exactly for the captured `:1000` commands (X/Y/rail/combined).

### 10.4 The decryptor, run at last (2026-09-12)

It ran. 87 272 bytes of plaintext, **3 766 strings**, each attributed to the methods that
load it. Three separate obstacles had to come off, and the first is why every earlier
attempt returned the same empty exception:

1. **A caller check, not a broken setup.** `lZnTEfWRBI` guards itself with
   `if (thisAssembly != new StackFrame(1).GetMethod().DeclaringType.Assembly) throw new Exception();`.
   Called through `MethodInfo.Invoke`, frame 1 belongs to mscorlib's reflection layer and
   never to the protected assembly, so it throws for *every* input. The message-less
   `System.Exception` was that bare `throw`. It was never evidence about initialisation:
   running `<Module>..cctor` and the declaring type's `.cctor` were reasonable steps that
   could not have helped, because nothing was uninitialised. The guard sits behind
   `if (PEhTCDAMsn < 75)`, an ordinary static `int32`; setting **that one field** to 1000
   by reflection retires the check. Setting every static int does not — it corrupts the
   decryptor's own state.
2. **The call-site idiom is three instructions, not two.** Real sites are
   `ldc.i4 A; ldc.i4 B; xor; call`, so the `call` lands at **+11**, not +5. A scanner built
   on `ldc.i4 <id>; call` finds exactly zero of the 6 235 sites. With the right pattern:
   **3 068 sites over 2 037 distinct ids.**
3. **The id is a byte offset, so no id list is needed.**
   `len = BitConverter.ToInt32(blob, id); s = Encoding.Unicode.GetString(blob, id + 4, len)`.
   The table is contiguous, so walking it from offset 0 yields all 3 766 entries without
   knowing a single id in advance.

**The finding that matters: this copy is a different build.** All four ids pinned in §10.1
resolve to their correct values, but at different offsets, and the deltas are not constant
(`0xF4`, `0x1C2`, `0x1C2`, `0x118`), so it is not a rebase:

| pinned id | value | offset in this build |
|---|---|---|
| `0x2398` | `"x"` | `0x00248c` |
| `0x26dc` | `"20"` | `0x00289e` |
| `0x26e4` | `"y"` | `0x0028a6` |
| `0x291a` | `"00"` | `0x002a32` |

The obfuscated method names this document recorded — `GndrwGNhW`, `USOecAvZC` — are absent
from it. That is the same fact, not a second one: those names are *ConfuserEx output*, not
the vendor's identifiers, and re-obfuscating the same source renames everything and relays
out the constant blob. Same application, rebuilt.

- The **shape** claims of §10.1 survive: they describe the vendor's source, which both
  builds share.
- The **id table** does not transfer, and neither does any method name. Anything in this
  build must be located **structurally**, by what it does.
- The four-id oracle is gone as a check on this file. What replaces it is the content: the
  table contains `192.168.1.116`, `192.168.2.116` and `192.168.1.106` — the two controllers
  and the required host address, matching §1 from an artefact that knew nothing of our
  analysis. That is a stronger confirmation of the two-board architecture than the ids were.

Two notes for anyone repeating this. de4dot reports this protector as **"Unknown
Obfuscator"**, so its `-cleaned.exe` and `-crx.exe` outputs leave the strings untouched —
work on the original file. And none of it requires the machine, the network, or any vendor
DLL; the one thing that does break is reflection over `Form1`, whose signatures reference
`halcondotnet`, so method *bodies* there are unreadable while their *names* are not.

### 10.5 Vocabulary recovered from the blob (2026-09-12) — UNVERIFIED

⚠ Everything in this section is what the vendor **wrote**, not what the board **does**. It
is attribution by co-occurrence — these literals are loaded by the same method — not a
reading of concatenation order, which still needs the IL. Nothing here may be sent to a
board until a capture confirms it. `smt_link::udp::MachineLink::jog` keeps refusing Z and R.

**The head link is called `za` by the vendor itself.** The literal
`za网络故障，请检查！` ("za network fault, please check") is loaded by `KT7SmF4WP`, the same
method that carries `设备正在复位，请稍后！` ("device is resetting"). So `sendza` in §10 was
not our descriptive invention — `za` is the vendor's own name for the second board, and it
most plausibly reads **Z + a(ngle)**, which would make the rotation letter `a`, not `r`.

**Complete datagrams present verbatim.** These are the strongest evidence in the dump,
because they are whole strings rather than fragments to be concatenated:

| family | instances | reading |
|---|---|---|
| `00<n>k` / `00<n>q` | n = 1…24, both letters, complete | one bank of 24 outputs, `k` and `q` opposed |
| `10<n>k` / `10<n>q` | 13…24, 181…190, 200 | a second bank, same opposition |
| `10<n>r` | 1, 2, 4, 6, 22, 23, 24, 31, 32, 33, 41, 42, 43, 123, 321, 666 | `r` distinct from `k`/`q` — a query, not a set |
| `10<n>D`, `10<n>w`, `10<n>n`, `101g` | 1…4 | three more letter families, few instances |

⚠ **This paragraph originally said "`k` = assert and `q` = release … not a guess". It had
the two backwards, and it *was* a guess.** Co-occurrence in one method shows a label and a
payload sit near each other, never which pairs with which. §10.7 pairs them properly: the
"open" labels go with **`q`**, the "close" labels with **`k`**. Recorded rather than quietly
fixed, because the error is instructive — an inversion on a vacuum valve drops the part, or
takes the nozzle down with suction already on. The `00<1…24>` bank being exactly twice
twelve is suggestive but still not established.

**Twelve Z axes, not one.** `z1`…`z12` appear as literals, and twelve distinct operator
messages `Z1不在原点！` … `Z12不在原点！` ("Z*n* is not at origin") are spread across four
different handlers, each checking its own subset. ⚠ This contradicts the four-axis X/Y/Z/R
model that `docs/legacy-system-report.md` states and that `smt-contract` encodes. Twelve
independently homed Z axes matches `HeadBank`'s twelve head positions far better than a
single shared Z does. **Do not change the contract on this evidence alone** — it is a
decompiled string table, and the report is a separate source that disagrees. It is a
question for the owner and the vendor, added to `docs/VENDOR-REQUEST.md`.

**Letter case splits the two boards, tentatively.** Upper-case `A B D E F G H I J M N` are
loaded only by `KT7SmF4WP` and `IWq4jVJHa` — the two methods that also carry the `za` fault
and the reset messages. Lower-case `a b c e f h i j m n` are loaded, alongside `00`, by four
manual-jog handlers that carry `设备正在自动贴装，请先停止再执行此操作` ("machine is
placing, stop first"). If that split holds, upper-case is the head board and lower-case the
gantry. It is a hypothesis with a clean test: one capture on `:2000` decides it.

**Peripheral vocabulary**, useful for naming things correctly elsewhere in this project:
`真空泵关闭` (vacuum pump off), `吸嘴有料，请先抛料` (nozzle still holds a part — discard
first), `封装库没有对应的吸嘴!` / `未找到对应吸嘴` (no matching nozzle in the package
library), `气动飞达` / `电动飞达` (pneumatic / electric feeder), `fd打开` `fd修改` `fd校正`
`fd连打` (feeder open / edit / calibrate / repeat-fire), `Z数据超限，请检查！` (Z value out
of range), `限位报警，请先复位解除报警` (limit alarm — reset to clear).

**What was still not known at the time of writing**: which letter is Z, which is the
rotation, and which datagram goes to which port. Co-occurrence could not answer that. The
concatenation order in the IL could, and did, the same day — **§10.6 supersedes this
paragraph**. The hypotheses above were tested there rather than left standing: the
upper/lower-case split held, and `k`/`q` and the `00<1…24>` bank are still untested.

⚠ When a capture is taken it is taken with the nozzle parked, nothing underneath, and a
hand on the E-stop — which is single-channel, has no external device monitoring and no
guard interlock, and **needs a person**: nothing stops this machine automatically except
software that may itself have failed.

### 10.6 The head grammar, read out of the IL (2026-09-12)

§10.5 said the remaining questions needed "the concatenation order in the IL, or a
capture". It was the IL, and it is **better evidence than a capture**: a capture is a
sample of what somebody happened to press, the IL is every branch the vendor ever wrote.

Method: disassemble, then fold the constant-loading idiom at each decryptor call site back
into its literal. The idiom is not only `ldc.i4 A; ldc.i4 B; xor` — it also uses `shl`,
`not`, `add` and `sub`, so folding it needs a small stack evaluator rather than a pattern
match. With that, 32 of 32 sites in the first handler folded, none failed.

**Every head datagram has one shape:**

```text
String.Concat("00", <int32>.ToString(), "<letter>")  ->  HrShw6BXJ(payload)
```

The letter is a **suffix**. ⚠ `"00"` is described here as a fixed header; it is a **field**
— §10.7 corrects this line. The §10.1 *shape* is confirmed from a second direction; the
constancy of its first field is not.

**The sender resolves the port question outright**, with no capture needed:

| method | address | port | used by |
|---|---|---|---|
| `HrShw6BXJ` | `IPAddress.Parse("192.168.2.116")` | `0x7d0` = **2000** | every lift and rotation handler |
| `T1hrhOJVB` | `IPAddress.Parse("192.168.1.116")` | `0x3e8` = **1000** | X/Y |

Both are `Encoding.ASCII.GetBytes` → `new UdpClient().Send(...)`. All nozzle traffic is on
`192.168.2.116:2000`.

**Which letter is which**, from four handlers with identical twelve-way structure:

| handler | letters | value it scales | axis |
|---|---|---|---|
| `KT7SmF4WP` | `A B C D E F G H I J M N` | `textBox45 × V3LshEnSL2`, also sets `textBoxZ.Text` | lift, **+** |
| `IWq4jVJHa` | same | `−textBox45 × V3LshEnSL2` | lift, **−** |
| `cJdAkZFuB` | `a b c d e f g h i j m n` | `90 × GuHs3EeUj1` | rotation, fixed 90° |
| `aEOK76KFhp` | same | `textBox41 × GuHs3EeUj1` | rotation, arbitrary |

So **upper-case is the lift and lower-case is the rotation**, twelve of each, and the
alphabet **skips `K`/`L`** (…`I`, `J`, `M`, `N`). The letter names the *nozzle*, not the
axis — the axis is the case.

**Direction is not in the letter — it is the sign of the integer.** The only difference
between the jog-up and jog-down handlers, across 3 400 bytes of otherwise identical IL, is
one opcode:

```text
KT7SmF4WP  IL_0142: ldloc.0            IWq4jVJHa  IL_018b: ldloc.0
                                                  IL_018c: neg          <--
           IL_0144: ldfld V3LshEnSL2              IL_018e: ldfld V3LshEnSL2
           IL_0149: mul                           IL_0193: mul
```

**Nozzle selection** is a twelve-target `switch` on the combo box's `SelectedIndex`, whose
case order matches the letter order exactly: case 0 → `A`/`a`, case 11 → `N`/`n`. It is
**0-based**, which is the one off-by-one worth naming out loud, since the operator-facing
labels are `Z1`…`Z12`.

**Twelve Z axes, now from a second and independent source.** §10.5 inferred this from
string co-occurrence and refused to act on it. The IL shows twelve separately addressed
lifts and twelve separately addressed rotations, in the vendor's own dispatch. That is no
longer a decompiled-strings inference. ⚠ It still does not go into `smt-contract`, because
`docs/legacy-system-report.md` says four axes and a disagreement between two sources is
settled by the vendor, not by whichever source is newer. Priority 3b in
`docs/VENDOR-REQUEST.md` stands.

**What the IL cannot give, and why Z and R are still refused:**

- `V3LshEnSL2` (steps per millimetre) and `GuHs3EeUj1` (steps per degree) are filled from
  the vendor's **runtime configuration**. The values are not in the binary. The integer on
  the wire is motor steps, so without those two numbers a lift command is a distance
  nobody knows — and a guessed lift scale is the nozzle driven into the board, not a wrong
  number. `docs/VENDOR-REQUEST.md` Priority 2 asks for exactly these.
- Whether the `K`/`L` gap means the twelve nozzles sit in two rows of six is not in the IL
  either. Same vendor question.

`smt_link::udp` is updated to match: `encode_head(mode, target, steps)` produces the real
datagram and `MachineLink::head_steps` sends it, both saying **steps** in their names;
`MachineLink::jog` still refuses `Axis::Z` and `Axis::R`, now with the correct reason —
there is no single Z or R axis to jog, and the scale is unknown. The old inferred `00100z`
is kept in one test as a standing reminder that it was plausible and wrong.

**One behaviour of the vendor's sender worth keeping in mind**, and worth *not* copying:
it ends in `catch (Object) { }`. A datagram that never leaves the host looks exactly like
one that arrived — the UI shows nothing either way. That is its own argument for why
chasing this particular answer on the machine would have been poor value, and it is why
`MachineLink::send_raw` reports short writes and socket errors instead.


### 10.7 Corrections and completions from the full IL sweep (2026-09-12)

A second pass over all twelve handlers and both senders — 1 943 send sites — corrected two
things written above and closed a question this document had sent to the vendor.

#### The command code is a FIELD, not a fixed header

The correction that matters most, because it changes what *identifies* a command:

```text
<code><signed int><letter>          identity = (port, code, letter)
```

| letter | board | codes seen |
|---|---|---|
| `x`, `y` | `:1000` | `00` |
| `A`–`J`, `M`, `N` (lifts) | `:2000` | `00`, and `10` for `A` |
| `a`–`j`, `m`, `n` (rotations) | `:2000` | `00` and `10` |
| `F` | `:1000` | `30`, `31`, … `41` — twelve of them |

Two consequences. **The same letter means different things** under a different code or on
the other board: lower-case `n` under `00` on the head board is nozzle 12's rotation, while
`10` + `1` + `n` on the *gantry* board stops the X jog. Anything that routes or refuses on
the letter alone gets this wrong.

⚠ This paragraph first continued: "`F` on `:1000` under codes 30…41 is a separate namespace
that is **also twelve wide** — the twelve nozzles again, from a third angle." That second
clause is **withdrawn** (§10.8). It is a separate namespace; the twelve had nothing to do
with nozzle addressing. Having just written that the letter alone is a trap, this document
walked into it one sentence later by letting a count of twelve stand in for a meaning.

`smt_link::udp` now carries `HeadMode` so the code cannot be assumed, and
`encode_head(mode, target, steps)` takes it explicitly. Which of `00` and `10` is relative
and which absolute is **not** established, so neither is named for a meaning it has not been
shown to have.

#### `q` is ON and `k` is OFF — §10.5 had it backwards

Paired directly against the operator labels, three independent times:

| on | off | what |
|---|---|---|
| `真空泵打开` + `10188q` | `真空泵关闭` + `10188k` | vacuum pump — ⚠ the strings are **button captions**, not descriptions; see §10.36 |
| `打开下相机LED` + `10190q` | `关闭下相机LED` + `10190k` | lower camera LED (`:1000`) |
| `打开上相机LED` + `1025q` | `关闭上相机LED` + `1025k` | upper camera LED (`:2000`) |

`打开` is "open/on", `关闭` is "close/off". Full payload vocabulary: 137 distinct forms on
`:1000`, 222 on `:2000`.

#### Twelve Z axes: answered in the binary, not by the vendor

Every one of the four X/Y jog handlers checks twelve named guards before moving —
`Z1不在原点！` … `Z12不在原点！` ("Z*n* is not at origin"), at `0x003cb2` through `0x003d7c`.
That is the vendor's own software refusing to move the gantry unless **twelve separate Z
axes** are each at their origin.

Three independent readings of their binary now agree: string co-occurrence (§10.5), the
twelve-way lift dispatch (§10.6), and these twelve homing guards. `docs/legacy-system-report.md`'s
"4 axes (X/Y/Z/R)" is a reverse-engineering simplification, not a fact about this machine.

⚠ `smt-contract`, `smt-planner`, `smt-protocol` and both firmware crates all encode the
four-axis model. That is now known to be the wrong shape, and changing it is a cross-crate
design change, not a rename — so it is **recorded here and not acted on**. It is the next
architectural decision this project owes itself.

#### The gantry side, for completeness

| handler | letter | `neg` | axis |
|---|---|---|---|
| `lHl2hllOJe` | `x` | — | X+ |
| `Sgx23Ulbbb` | `x` | `IL_03f3` | X− |
| `Dgu2lrb1tE` | `y` | — | Y+ |
| `c0S2Qmo2GK` | `y` | `IL_03f7` | Y− |

The same one-opcode symmetry as the lifts. Two differences from the head side: the jog
distance comes from a `DomainUpDown` (`AaCv5svLvi`), not `textBox45`; and the scale is a
separate field per axis — ⚠ this paragraph originally named `QsDsumaT9L` for all four
handlers, which was an over-generalisation from the two X ones. **X± use `QsDsumaT9L`, Y±
use `C98sruTIGY`** (§10.14), alongside `V3LshEnSL2` (pulses/mm, lifts) and `GuHs3EeUj1`
(pulses/degree, rotations) on the head board. Four scale fields, not three.

**`QsDsumaT9L`'s runtime value is one we already have**: the X-jog capture pins it at 100
units per mm, which is `UNITS_PER_MM`. That is a clean cross-check between two kinds of
evidence — and it is also why the other two scale factors must not simply be assumed to be
100. Nothing says the three axes share a scale.

Two jog-**stop** commands, from the jog buttons' mouse-release handlers:

| handler | payload | reading |
|---|---|---|
| `HnHVZ7uw9` | `101n` | stop the X jog |
| `LVxy02ldg` | `102n` | stop the Y jog |

⚠ No equivalent is known for the head board. A stop that is not known is not a stop that can
be issued, so `encode_gantry_jog_stop` returns `None` for Z and R rather than inventing one.
What actually stops both boards remains the E-stop — single-channel, no external device
monitoring, no guard interlock, and it **needs a person's hand**.

`T1hrhOJVB` is byte-for-byte `HrShw6BXJ` with `192.168.1.116` and `0x3e8` = 1000: the two
senders differ only in address and port, which is exactly what §1 deduced from two
`IPAddress.Parse` calls. The dispatcher also uses a composite format string `20{0}x{1}y` six
times, confirming `encode_move_xy` from a second direction.

#### Two stated limits on the above

Kept because they bound what may be relied on:

1. The code table comes from a **ten-line window before each `Concat`**, not full dataflow
   analysis. It is definitive for the eight jog handlers, which were read line by line; for
   the remaining sites it is a sample.
2. ~~The row `f` → `:1000` under code `10` (76 sites) is unresolved.~~ **Resolved — §10.8.**
   The suspicion was right: it is not a rotation letter at all.


### 10.8 `f` on the gantry board is a speed percentage (2026-09-12)

The one row §10.7 left open, run to ground — and it takes a claim of §10.7's with it.

```text
"10" + XQUsWwweD1[i] + "f"      ->  192.168.1.116:1000
```

`XQUsWwweD1` is a `new int[12]` (`ldc.i4.s 12; newarr Int32`). What settles the meaning is
not the array but the **clamp**, which appears at 120 sites, one shape at every one of them:

```text
if (v > 100 || v <= 0) v = 100;
```

A range of 1…100 defaulting to 100. No coordinate axis is clamped like that; a percentage
is. And the control it reads from is named, unambiguously, in `InitializeComponent`:

| control | label |
|---|---|
| `label58` | `速度` — "speed" |
| `v4ZhrhpiBo` | `textBox速度调节` — "speed adjustment" |

All 23 UI handlers parse that box and write **slot 0**. Only the automatic-cycle dispatcher
`TanlDPq44` touches slots 1–11.

**So the same letter carries two unrelated meanings, keyed by port:**

| letter | `:1000` | `:2000` |
|---|---|---|
| `f` | speed percentage — `10<1…100>f` | nozzle 6's rotation — `00<steps>f` |

The assumption that there is one letter namespace is dead. `MachineLink` must key on the
port, or it will read a speed setting as a nozzle rotation.

#### The withdrawn inference, and why it is worth keeping visible

§10.7 saw twelve slots and reached for the twelve nozzles. **The index never enters the
datagram.** Slots 1 and 2 emit byte-identical payload shapes:

```text
IL_1fca:  ldc.i4.1     ; XQUsWwweD1[1]  ->  "10" + v + "f"
IL_216f:  ldc.i4.2     ; XQUsWwweD1[2]  ->  "10" + v + "f"
```

The array is per-nozzle *host-side memory*, not protocol addressing. The count of twelve was
read correctly and its meaning was bolted onto the wrong thing — one sentence after this
document warned that a letter alone proves nothing. A number alone proves nothing either;
twelve of something is not evidence that it is the twelve nozzles.

⚠ That does **not** weaken §10.7's twelve-Z finding, which rests on twelve named homing
guards (`Z1不在原点！`…`Z12不在原点！`) and a twelve-way lift dispatch — meanings, not
counts. The same correction applies to `F` under codes 30…41: a third namespace, not nozzle
6's lift.

One thing the array does establish, weakly: the vendor's host keeps a **per-nozzle speed**,
twelve of them. That is a fact about their model, not about the wire.

`smt_link::udp` gains `encode_gantry_speed_percent`, which returns `None` outside 1…100
rather than copying the vendor's silent default to 100 — asking for speed 0 and being given
full speed is exactly the kind of surprise this project exists to remove.


### 10.9 `F` under codes 30–41 is the flight camera's trigger table (2026-09-12)

The last open row, and the one that changes how this protocol has to be modelled.

It is neither a lift nor a rotation. It is the set of positions at which the **flight
camera** fires as the head passes, one per nozzle — and **the nozzle number is in the
command code**, not in the letter.

The whole button sequence, from `SUv2CGN9bN` (the handler behind `PlR4i4mDOo`, which loads
the label `发送飞行速度`, "send flight speed"):

```text
MyCamera.SetFloatValue("ExposureTime", …)
MyCamera.SetEnumValue("TriggerSource", …)
"44" + <field> + "Q"                          -> :1000
Thread.Sleep(38)
"45" + <textBox飞行速度> + "Q"                 -> :1000
"30" + V_2 + "F"  …  "41" + V_13 + "F"        -> :1000
```

The twelve values are computed from one reference, as offsets from a base:

```text
V_2  = |(GBIPltbpcs + 提前触发拍照距离) × QsDsumaT9L|        base, nozzle 1
V_3  = V_2 + |(XbPeRTheKo − vR1enGqLVa) × QsDsumaT9L|       nozzle 2
…
V_13 = V_2 + |(khCeH73PyY − vR1enGqLVa) × QsDsumaT9L|       nozzle 12
```

Three things make the reading certain rather than plausible:

1. The scale is **`QsDsumaT9L`** — the *X/Y* scale, the one the gantry jog handlers use and
   the one our capture pins at 100 units/mm. So the unit is gantry steps: not a lift, not
   an angle.
2. The base comes from a box labelled `提前触发拍照距离` — "distance to trigger the photo
   in advance". That belongs to a camera, and to nothing else.
3. Eleven of the twelve are `|(field_i − vR1enGqLVa) × scale| + base` — offsets of each
   nozzle from one common reference, which is what a per-nozzle trigger table is.

#### A nozzle is addressed three different ways

This is the finding that matters for the code, more than the camera itself:

| command | port | where the nozzle number lives |
|---|---|---|
| `00<steps><A…N>` | 2000 | in the **letter** |
| `00<steps><a…n>` | 2000 | in the **letter** |
| `<30…41><pos>F` | 1000 | in the **code** |
| `10<pct>f` | 1000 | **nowhere** — it is global |

The first three are all twelve wide and put the index in a different field each time. Any
model that treats "the letter" as the nozzle cannot express `31F` at all. `smt_link::udp`
therefore carries `encode_flight_trigger_position(nozzle, units)` as its own constructor,
with `FLIGHT_TRIGGER_BASE_CODE = 30`, rather than bending `HeadTarget` to fit.

#### `Q` is another code family, and it needs a gap

`44<int>Q` and `45<speed>Q` are both flight-camera parameters on `:1000`. Between them the
vendor puts a literal `Thread.Sleep(38)`.

⚠ Recorded as `VENDOR_Q_DATAGRAM_GAP`, as an observation **about the vendor**, not a
measured property of the board. It is **not** a general rate limit — §10.10 shows the same
handler firing the twelve `F` positions back to back with no sleep at all, so the board
takes a burst. Whatever the 38 ms is for, it is specific to these two. Worth reproducing
where the sequence is reproduced: the vendor's own sender swallows every socket error
(§10.6), so their software would never have told them if it mattered.

#### The same limit as everywhere else

`vR1enGqLVa` and the eleven nozzle-offset fields are filled from vendor runtime
configuration, so **the formula survives the binary and those numbers do not** — the same
wall as `V3LshEnSL2` and `GuHs3EeUj1`.

⚠ This paragraph originally put `GBIPltbpcs` in that list. It does not belong there: it is
a constant `30`, assigned in the form's constructor and never written again (§10.10). The
distinction is worth getting right, because it changes what is actually out of reach.


### 10.10 `Q` under codes 44 and 45 — and the lead that may close the last blocker

`Q` appears at only four sites in the whole binary. Two are the flight-camera button of
§10.9; the other two are on the *other* board.

#### `446Q` is a fixed datagram, not a parameter

```text
"44" + g1yPQACoJ8.ToString() + "Q"   ->  T1hrhOJVB  ->  :1000
```

`g1yPQACoJ8` appears three times in the binary: the field declaration, one write, one read.
The write is `ldc.i4.6; stfld` in the form's constructor. No setter, no control, no config
read. The command is therefore always the same nine bytes:

```text
446Q
```

What the `6` *means* is still unidentified, so `FlightCameraParam::Code44` stays named for
its code. A constant whose value is known and whose meaning is not is still a constant.

#### `45<text>Q` is sent without any validation

```text
"45" + textBox飞行速度.Text + "Q"    ->  :1000        default 1000  ->  451000Q
```

No `Parse`, no `TryParse`, no clamp — the box's **raw text** goes onto the wire. That is in
flat contradiction with `10<pct>f`, which the same program clamps to 1…100 at 120 separate
sites. Ours takes an `i64`, deliberately stricter than the original.

The same pattern holds for the fourth `Q` site, which is a different command on the other
board: `TanlDPq44` and `JGi2w5ciaQ` send `"10" + kMluui6Jrs.Text + "Q"` to **`:2000`**,
again raw, default `20`. Its meaning is settled in §10.11 — it is the **purge / blow
time**. **Third independent instance of the rule** that the letter is not the key: `f`, `F`
and now `Q` each mean unrelated things depending on port and code.

#### Correction: `GBIPltbpcs` is not runtime configuration

§10.9 listed it among the fields "filled from vendor runtime configuration". It is not —
it is `ldc.i4.30; stfld` in the constructor, right beside `g1yPQACoJ8 = 6`. The `30F` base
is `GBIPltbpcs (= 30) + textBox提前触发拍照距离`, and that box's default (`9`) is in
`InitializeComponent` too.

#### The lead worth following next

That correction generalises, and it may matter more than anything else in §10.

`InitializeComponent` carries the **default text of every control**. "Filled from runtime
configuration" describes where a value may *change*; it is not proof that its default is
unknown. Several numbers this document has filed as unrecoverable were only ever
unrecovered:

| wanted | filed as | worth re-checking |
|---|---|---|
| `V3LshEnSL2` — steps/mm, lifts | runtime config | is it backed by a control with a default? |
| `GuHs3EeUj1` — steps/degree | runtime config | same |
| `vR1enGqLVa`, eleven nozzle offsets | runtime config | same |

If any of those is a text box, its default is already in the binary. That would close the
step-scaling blocker — the last thing between this software and commanding a nozzle —
without the vendor and without touching the machine.

⚠ A default is a **starting point, not this machine's calibration**. It would enter as
`ParameterSource::Nameplate` with `ValidationState::Unvalidated`, exactly like every other
vendor figure, and it must be confirmed by measurement before any lift moves. A default
that happens to be wrong for this machine, trusted as a scale, is still the nozzle driven
into the board. What it buys is knowing what number to expect before you measure — which is
faster and much safer than measuring blind.


### 10.11 The purge valve, and the vendor's own names for the two boards (2026-09-12)

Two results, and the second explains a pattern this document has been describing without
being able to say *why*.

#### `10<t>Q` on the head board is the purge / blow time

The control names survived the obfuscator intact:

| control | label | default |
|---|---|---|
| `kMluui6Jrs` | `textBox吹气` — blow box | `20` |
| `FqBuF0dWFt` | `checkBox吹气` — blow checkbox | — |
| group box | `使用吹气功能` — "use the blow function" | — |
| label | `设置吹气时间` — "set the blow time" | — |

`JGi2w5ciaQ` is 51 lines and unambiguous:

```text
if (!q5LEe4aPud) return;
if (!x2k7KxgQeQ) { MessageBox("上主板网络故障，请检查！"); return; }

if (checkBox吹气.Checked) {
    send("1022r");                        enable
    Thread.Sleep(58);
    send("10" + textBox吹气.Text + "Q");   time
}
if (!checkBox吹气.Checked) {
    send("1032r");                        disable
}
```

With the defaults: `1022r` → pause → `1020Q`. ⚠ The **unit** of the time is not
established — "set the blow time" and a default of 20 make milliseconds the obvious
reading, and it is only a reading.

This is the wire side of the purge valve that `smt-contract/src/pneumatic.rs` already
models. The contract's interlocks decide when a purge is legal; these bytes are only how it
is said. ⚠ And the machine's standing residuals are unchanged by knowing them: the E-stop is
single-channel, has no external device monitoring and no guard interlock, and **needs a
person** — a valve command that reaches the board is not a valve command anything can undo
automatically.

Raw `get_Text()` goes onto the wire here too, with no `Parse` and no clamp. ⚠ This
paragraph first called it a "fourth case" by counting `45<v>Q`, `10<t>Q` **and** "the two
blow sites" — but the two blow sites *are* the `10<t>Q` sites. The correct count is
**three sites across two commands**: `45<v>Q` once, and `10<t>Q` twice (`TanlDPq44`,
`JGi2w5ciaQ`). Against `10<pct>f`'s 120 clamp sites, the point stands either way: the
validation discipline in this program is not uniform, which is worth knowing before
trusting any of its inputs. The point standing is not a reason to leave the number wrong.

Two different vendor pauses now exist — 38 ms between the two `Q` of the camera sequence,
58 ms between blow-enable and blow-time — in different sequences. Two lengths in two places
is not a rate limit. Each looks like it waits for something specific, and what, is not known.

#### The two boards have names, and the names explain everything

The vendor's fault strings separate the controllers, and the flags are unambiguous:

| flag | messages | board | endpoint |
|---|---|---|---|
| `x2k7KxgQeQ` | `上主板网络故障`, `za网络故障` | **上主板** — upper main board | `192.168.2.116:2000` |
| `XLq7g44Fyy` | `下主板网络故障`, `设备已断开` (78 sites) | **下主板** — lower main board | `192.168.1.116:1000` |

And `za网络故障!!!` / `xy网络故障!!!` name the two buses:

- **`za`** — Z and angle → upper board, `:2000`
- **`xy`** — X and Y → lower board, `:1000`

That is the answer to a question this document kept restating as an observation: why
`A`…`N` and `a`…`n` always go to 2000 and `x`/`y` always to 1000. **The naming was never
arbitrary** — the letters *are* the bus names, and `sendza` in §10 was the vendor's word for
their own bus, not a description we invented. `ControllerId::vendor_name` and
`ControllerId::bus_name` now carry both, because an operator reading the machine's manual or
talking to the factory meets `上主板`, not "head board", and a translation table that lives
only in someone's head is one that gets lost.

#### Vocabulary, by board

| `:2000` — 上主板 / `za` | `:1000` — 下主板 / `xy` |
|---|---|
| `00<steps><A…N>` — lift, nozzle in letter | `00<steps>x\|y` — X/Y jog |
| `00<steps><a…n>` — rotation, nozzle in letter | `20<x>x<y>y` — coordinated move |
| `10<t>Q` — purge time | `10<1…100>f` — speed percentage |
| `1022r` / `1032r` — purge on / off | `<30…41><pos>F` — camera trigger, nozzle in code |
| `1025q` / `1025k` — upper camera LED | `446Q`, `45<v>Q` — flight-camera parameters |
| | `10190q` / `10190k` — lower camera LED |
| | `10188q` / `10188k` — vacuum pump |
| | `101n` / `102n` — stop the X / Y jog |

#### The gate, followed: `q5LEe4aPud` is a startup latch, and it exists to suppress a bug

Three references in the whole binary — the declaration (default `false`), one write, one
read — and it never returns to `false`. A one-way latch.

```text
.field private bool q5LEe4aPud              declaration, default false
SXcuPpiXV   IL_62b8:  stfld <- ldc.i4.1     the only write
JGi2w5ciaQ  IL_0001:  ldfld                 the only read
```

The writer is `Form1_Load` (registered at `IL_56fcb` via `add_Load`), and the write is its
**last unconditional act**. All three branches into `IL_62b6` are `leave` instructions —
the success path, and one from inside a `catch [Object]` — and none is a `brtrue`/`brfalse`.
So even when config loading fails and the operator sees `当前坐标数据加载失败!` ("failed to
load the current coordinate data"), the flag is still set.

**So it means only "`Form1_Load` has finished".** Its entire purpose is to stop
`JGi2w5ciaQ` firing while the form is being built: `InitializeComponent` assigns
`checkBox吹气.Checked`, that assignment raises `CheckedChanged`, and without the latch the
program would **send a real `1022r` + `1020Q` to the machine at startup** — a purge nobody
asked for, from a window that has not finished opening.

That is worth more than the flag is. It is a UI-initialisation event reaching a valve, and
the vendor's fix was a boolean rather than not wiring the event that way. `smt-app` has no
equivalent path by construction — commands originate in the planner and pass
`smt_contract::degraded::admits`, not in a control's change notification — and this is a
concrete reason that separation is worth keeping.

⚠ **Correction to the paragraph this replaces**, which said the flag was "worth following"
for anything reproducing the sequence. It is not: after the form loads it is always `true`,
so a reimplementation can ignore it entirely. The guard that *does* matter in the same
handler is the second one:

```text
if (!x2k7KxgQeQ) { MessageBox("上主板网络故障，请检查！"); return; }
```

That is the **live** network state of the upper board, and it really can go false while the
machine is running. ⚠ `MachineLink` has no equivalent pre-check today: it sends and reports
the socket error, where the vendor refuses to send at all when it knows the board is down.
Ours is the better failure (theirs swallows the error, §10.6) but it is not the same
behaviour, and the difference is named here rather than left to be discovered. `UdpHealth`
already tracks what such a check would need; wiring it into `MachineLink` is a design
decision, not a rename, and has not been made.

#### Where the missing numbers live

⚠ This section originally pointed at `il/SXcuPpiXV.il` (`Form1_Load`) as the place holding
every config-file read path. **It is not there.** The configuration is read in
`Form1::.ctor`, and `Form1_Load` contains no reference to the scale boxes at all — see
§10.13, which found the file. The lead was right in kind and wrong in place.


### 10.12 The three scale factors — the §10.10 lead paid off (2026-09-12)

The last blocker, and it was never in the vendor's hands.

All three come from **text boxes labelled `脉冲当量`** ("pulse equivalent"), parsed in the
form's constructor and again in `D67xwAHpP` (a reload-parameters button — the same block,
copied):

| field | box | unit | drives |
|---|---|---|---|
| `QsDsumaT9L` | `textBoxXmc` | pulses/mm | X/Y jog, camera trigger positions `30F`…`41F` |
| `V3LshEnSL2` | `textBoxZmc` | pulses/mm | the twelve lifts, `A`…`N` |
| `GuHs3EeUj1` | `textBoxAmc` ÷ 360 | pulses/**degree** | the twelve rotations, `a`…`n` |

#### The arithmetic confirms itself

`textBoxAmc` has a designer default of **1600** — pulses per full revolution. Dividing by
360 gives 4.444… per degree, and `cJdAkZFuB`'s fixed 90° rotation sends `90 × 4.444…`:

```text
90 × 4.4444… = 400
```

A round 400 out of an un-round intermediate. That is what makes this a **confirmation**
rather than a reading — an incorrect interpretation would not land on an integer. The other
two axes have no division because their boxes are already per-millimetre.

And the gantry scale has a second, independent check: `QsDsumaT9L` is what our X-jog capture
pins at 100 units/mm, which is `UNITS_PER_MM`. Two entirely different kinds of evidence
agreeing on one number.

⚠ The `.ctor` *initialisers* (`QsDsumaT9L = 10`, `V3LshEnSL2 = 6`, `GuHs3EeUj1 = 6`) are
**not** the machine's values — they are overwritten a few hundred bytes later in the same
constructor by the `TryParse` from each box. `10` in particular is a decoy next to the
captured 100. Anyone reading the constructor alone would adopt the wrong number.

#### A real defect, and the type that refuses it

Every one of the three is parsed the same way:

```text
ldflda  float64 Form1::GuHs3EeUj1
call    bool Double::TryParse(string, float64&)
pop                                   <- the result is discarded
```

`TryParse` **zeroes its `out` on failure**, and the `pop` throws away the only signal that
it failed. So an empty or malformed box silently yields a scale of **0**, after which every
move encodes as `000A`, `000x` and so on — no error, no message, and a machine that simply
stops moving. For the rotation it is worse: `0 / 360` is still 0.

`smt_link::udp::StepScale` rejects zero, negative, infinite and NaN at construction, and
`encode_head_scaled` takes one explicitly. The program this was read from does not do that,
and a machine that quietly stops moving is a machine somebody will stand in front of to find
out why.

#### What this changes

`docs/VENDOR-REQUEST.md` Priority 2's scaling question is **no longer blocked on the
factory**. The values live in the machine's own configuration, and §10.13 names the file.
The shop's files were backed up before the Windows host was wiped, so this machine's actual
calibration is most likely already in hand.

⚠ Recovered is still not measured. Any value obtained this way enters as
`ParameterSource::Nameplate` with `ValidationState::Unvalidated`, exactly like a vendor
figure, and `docs/MEASUREMENT-PROTOCOL.md` still decides what the machine actually does. A
number that is right for the *vendor's* machine and wrong for this one, trusted as a lift
scale, is still the nozzle driven into the board. And the E-stop that would end that is
single-channel, unmonitored, unguarded, and **needs a person's hand**.

#### One thread left hanging

`D67xwAHpP` and `TanlDPq44` also send the Z scale *to the lower board*, as `"50" + …`. Why
the gantry controller needs the lift's pulse equivalent is not obvious — coordinated motion
or the flight camera are the guesses. The `50…` family is unopened.


### 10.13 The configuration file, and a trap in it (2026-09-12)

The file is named, the three scales are located to the column, and one finding here is a
correctness trap rather than a fact.

#### The file

```text
new FileStream("贴片机运行参数.txt", Open, Read)     "placement machine running parameters"
new StreamReader(stream, Encoding.Unicode)          UTF-16
ReadLine(); pop                                     line 1 is discarded
ReadLine().Split(',')                               line 2
```

Relative path — it sits beside the executable. UTF-16, comma-separated, read **sequentially**,
so line order is the schema. The whole configuration is this one file.

⚠ And it is read in **`Form1::.ctor`**, not `Form1_Load`. §10.11 said the opposite and sent
the next reader to a 6 688-line file that does not contain it. The lead was right in kind
and wrong in place, which is the more annoying way to be wrong.

#### The three scales, by column

Line 2 is labelled `脉冲当量` ("pulse equivalent") and has five columns —
`Xmc, Ymc, Zmc, Amc, Bmc`:

| field | column | unit |
|---|---|---|
| `QsDsumaT9L` | `line2[0]` — `Xmc` | pulses/mm, X/Y jog and the camera triggers |
| `V3LshEnSL2` | `line2[2]` — `Zmc` | pulses/mm, the twelve lifts |
| `GuHs3EeUj1` | `line2[3] / 360` — `Amc` | pulses/degree, the twelve rotations |

**The oracle is in the same line as the answers.** Column 0 is what our X-jog capture pins
at 100. If the file's column 0 reads 100, then columns 2 and 3 are trustworthy to the same
degree — same file, same line, same parse, one confirmed value. That is a far better
position than measuring a lift scale blind.

#### The eleven nozzle offsets

Lines 12–14, eight columns each, four `(x, y)` pairs per line:

```text
line 12:  x1x,x1y   x2x,x2y   x3x,x3y   x4x,x4y
line 13:  x5x,x5y   x6x,x6y   x7x,x7y   x8x,x8y
line 14:  x9x,x9y  x10x,x10y x11x,x11y x12x,x12y
```

Nozzle *N*'s X coordinate is line `12 + (N−1)/4`, column `2 × ((N−1) mod 4)`. Nozzle 1 is
the reference the `30F`…`41F` trigger table is computed against. The `y` columns exist in
the same lines and the `F` command does not use them.

Line 18 column 5 is the purge time — so `kMluui6Jrs`'s designer default of 20 is not this
machine's value either.

#### ⚠ The trap: the board holds its own copy of the scale

`D67xwAHpP` is a parameter-upload block — `S` and `p` pairs across prefix bands 50–53,
61–62, 71–74, 81–82, 91–92, with `Thread.Sleep(8)` between sends. Three are fully read:

```text
"51" + (QsDsumaT9L × textBoxXtzw).ToString("f0") + "S"   -> :1000    X initial stop, pulses
"52" + (C98sruTIGY × textBoxYtzw).ToString("f0") + "S"   -> :1000    Y initial stop, pulses
"50" + V3LshEnSL2.ToString("f2")                 + "p"   -> :2000    the lift scale itself
```

⚠ The first two were written here as "travel limit". They are the **initial stop
position** — §10.15 reads the designer labels and corrects it.

(`f0` and `f2` are `ToString` format strings, not payload — the same `"f2"` literal that
appears in the lift jog handlers.)

**So the host does not merely convert with the scale; it sends the scale to the board.** A
host that computes its own factor and never sends `50…p` leaves the board converting with
whatever it was last told, and every move is silently mis-scaled — on a lift, the nozzle
stopping somewhere other than where it was commanded. `encode_head_scale_upload` exists for
this reason and its documentation says so in those words.

#### ~~An open question this exposes~~ — closed, and it was our error (§10.14)

This section asked whether the vendor's jog path and parameter upload disagreed about the
Y scale. They do not. The four jog handlers do **not** all use `QsDsumaT9L`: X± use it and
Y± use `C98sruTIGY`, symmetrically, in both the manual and automatic paths. §10.7's claim
that all four share one scale was an over-generalisation from two handlers that both
happened to be X. There is no vendor inconsistency here — there was a reading error here.

Bands 61–92 are unopened. They are not needed to command a nozzle.

#### The concrete next step

Find `贴片机运行参数.txt` in the backup of the shop's Windows host and read line 2. It is
UTF-16 and comma-separated, so `iconv -f UTF-16 | sed -n 2p` is the whole job. Check column
0 against 100 first — if it agrees, columns 2 and 3 are this machine's real lift and
rotation scales.

⚠ Read is still not measured. Whatever comes out enters as `ParameterSource::Nameplate` with
`ValidationState::Unvalidated` and still faces `docs/MEASUREMENT-PROTOCOL.md`. Two of these
numbers have never been checked against anything, and the E-stop that would end a mis-scaled
lift is single-channel, unmonitored, unguarded, and needs a person's hand.


### 10.14 The file, found — and the numbers (2026-09-12)

`贴片机运行参数.txt`, 1 448 bytes, UTF-16LE, 21 lines, recovered from the backup of the
shop's Windows host. Its structure matches the map derived from the IL line for line.

⚠ Four identical UTF-16 copies exist in the backup plus one **re-encoded UTF-8** copy. The
UTF-8 one will not load in the vendor software: its `StreamReader` takes `Encoding.Unicode`
explicitly. Anything that round-trips this file must keep the encoding.

#### The oracle passed

```text
line 1:  ===***贴片机运行数据***===     header, discarded
line 2:  100,100,100,6400,400
         Xmc Ymc Zmc  Amc  Bmc
```

| field | value | unit |
|---|---|---|
| `QsDsumaT9L` = `Xmc` | **100** | pulses/mm — *independently pinned at 100 by the X-jog capture* |
| `C98sruTIGY` = `Ymc` | 100 | pulses/mm |
| `V3LshEnSL2` = `Zmc` | 100 | pulses/mm |
| `GuHs3EeUj1` = `Amc`/360 | 6400/360 = 17.7̄ | pulses/degree |

Column 0 is the one number two entirely unrelated kinds of evidence agree on. And the
rotation has its own second check: the vendor's fixed quarter turn sends `90 × 17.7̄` =
**exactly 1600**. A round integer out of an un-round intermediate, twice over.

⚠ An earlier section guessed 1600 pulses per *revolution* from a designer default. The real
figure is **6400**; the designer default was not this machine's value, exactly as that
section warned about defaults in general and then half-relied on anyway.

`Xmc == Ymc` on this machine, so a single `UNITS_PER_MM` is numerically right — **by
configuration, not by identity**. The protocol has two fields and the vendor uses one each.

#### The twelve nozzle X offsets, and why they are not one population

Lines 12–14, four `(x, y)` pairs each. Offsets from nozzle 1, and the pulse values the
`31F`…`41F` trigger table carries at 100 pulses/mm:

| nozzle | X (mm) | X − X₁ | pulses | step from previous |
|---|---|---|---|---|
| 1 | −149.74 | 0 | reference | — |
| 2 | −171.99 | −22.25 | 2225 | 22.25 |
| 3 | −193.94 | −44.20 | 4420 | 21.95 |
| 4 | −215.84 | −66.10 | 6610 | 21.90 |
| 5 | −236.44 | −86.70 | 8670 | 20.60 |
| 6 | −259.34 | −109.60 | 10960 | 22.90 |
| 7 | −282.94 | −133.20 | 13320 | 23.60 |
| 8 | −304.54 | −154.80 | 15480 | 21.60 |
| 9 | −375.42 | −225.68 | 22568 | **70.88** |
| 10 | −397.42 | −247.68 | 24768 | 22.00 |
| 11 | −419.42 | −269.68 | 26968 | 22.00 |
| 12 | −441.42 | −291.68 | 29168 | 22.00 |

⚠ **Two regimes, and they should not be carried at one confidence.** Nozzles 1–8 have
irregular steps (20.60 … 23.60) and a Y that differs per nozzle (−351.21 … −351.71): the
signature of *taught* values. Nozzles 9–12 step by exactly 22.00 and share an **identical**
Y of −348.15 to two decimals: the signature of *nominal, untaught* values. Between 8 and 9
sits a 70.88 mm jump that no 22 mm pitch explains.

That cannot be settled from the file or the IL — it is a numeric pattern, not a proof. But
it is recorded as a blocking `MigrationGap`, because carrying all twelve as one population
would let four nominal numbers pass as calibration, and a nominal nozzle offset is a part
placed where the machine believes the nozzle is rather than where it is.

#### What entered the contract

`LegacyFile::RunParameters` (with its UTF-16 warning), `Unit::PulsePerMillimeter`,
`Unit::PulsePerDegree`, and `PulseEquivalents::from_line2`, which applies the vendor's
`Amc / 360` and **refuses zero** — the value the vendor's own `TryParse(…); pop` produces
from an empty field and then commands every move with. Two blocking gaps: the scales are
read and not measured, and the nozzle offsets are not one population.

⚠ Read is still not measured. Two cross-checks confirm the X scale and the rotation
arithmetic; **neither touches the Z lift**, and none of them says the file matches this
machine's drive train today. A lift scale that is wrong, trusted, is the nozzle driven into
the board — and the E-stop that would end it is single-channel, has no external device
monitoring and no guard interlock, and needs a person's hand.


### 10.15 Travel envelope, the parameter bands, and a frame that cannot be split (2026-09-12)

#### A correction: line 7 is not a limit

The designer's group-box labels settle two lines that had been read from their values:

| line | field | label | meaning |
|---|---|---|---|
| 7 | `tzw` | `初始停止位` | **initial stop position** |
| 8 | `xc` | `负限位` | **negative travel limit** |

```text
line 7  初始停止位 :  113.33, 135, 2, 50
line 8  负限位     :  -660, -430, 100, 30
```

So `51S` / `52S` upload the *stop position*, not the limit — `113.33 × 100 = 11333` and
`135 × 100 = 13500` pulses, giving `5111333S` and `5213500S`. The code that named them
`encode_gantry_travel_limit_*` was wrong and is now `encode_gantry_initial_stop_*`.

#### A third confirmation of a number already in the contract

`smt_contract::migration` has carried `LEGACY_X_LIMIT_MM = -660.0` and
`LEGACY_Y_LIMIT_MM = -430.0` since Phase 0, from the legacy report. Line 8 of the machine's
own configuration reads **−660, −430**. A document and a config file, written by different
people for different purposes, agreeing exactly.

The envelope also makes sense of the rest: X runs −660…0, Y −430…0, and the twelve nozzles
span −441.42…−149.74 — 291.68 mm of head inside 660 mm of travel. The X initial stop of
**+113.33** sits outside the placement envelope entirely, which is what a home reference
should do.

#### The parameter bands, and the board each goes to

| code | payload | board |
|---|---|---|
| `50p` | the lift scale (`V3LshEnSL2`, `f2`) | `:2000` |
| `51p` / `52p` / `53p` | Z reset, nozzles 1–4 / 5–8 / 9–12 | `:2000` |
| `51S` / `52S` | X / Y initial stop, pulses | `:1000` |
| `61S` / `62S` / `61p` | `初速度` — initial speed, X / Y / Z | both |
| 71–74, 81–82, 91–92 | `高速度` / `加速度` / `复位速度`, same shape | both |

**`S` goes to the lower board, `p` to the upper.** A fifth letter family, and the same rule
as everywhere: the letter is meaningless without the port. Note that `51p` and `51S` are the
same code on different boards meaning unrelated things.

The Z reset splitting into three groups of four mirrors the config file's own grouping of
the nozzles four to a line — the same twelve, partitioned the same way, for the third time.

#### ⚠ A frame that cannot be split, and the vendor emits it anyway

`D67xwAHpP` packs each Z-reset group with `String.Concat(string[])` and **no separator**:

```text
line 19:  10,10,10,10   ->   "5110101010p"
```

Readable only because every value happens to be two digits. A configuration holding `5` and
`100` would produce `51` + `5` + `100` + `10` + `10` — a frame no receiver can split, sent
without complaint. The shipped configuration holds only two-digit values, so it never shows
in practice, which is exactly how this kind of defect survives for years.

`encode_z_reset_group` returns `None` unless every value is exactly two digits. Refusing to
emit an unparseable frame is cheap; the bug it prevents is a head board acting on a number
nobody sent.

#### What is still only *read*

`QsDsumaT9L = 100` is confirmed against a live capture. `V3LshEnSL2 = 100` and
`GuHs3EeUj1 = 17.7̄` are not. The rotation has one internal consistency check — 90° → exactly
1600 pulses, a clean quarter of 6400 — and **self-consistency is not measurement**. For the
Z lift there is not even that. ⚠ It is the one axis that moves toward the board, and the
E-stop that would end a mis-scaled descent is single-channel, has no external device
monitoring and no guard interlock, and needs a person's hand.


### 10.16 Line 8 is two quantities, and the limits never leave the host (2026-09-12)

Two findings that land on the safety register rather than the protocol.

#### Line 8 is not uniform

Traced through `Controls.Add` rather than by label proximity:

| column | field | group box | value | meaning |
|---|---|---|---|---|
| 0 | `Xxc` | `X负限位` | −660 mm | negative travel limit |
| 1 | `Yxc` | (same group, untitled) | −430 mm | negative travel limit |
| 2 | `Zxc` | `最大行程` | 100 mm | **maximum stroke**, positive |
| 3 | `Axc` | `最大行程` | 30 | **maximum stroke**, positive |

§10.15's third confirmation stands — columns 0 and 1 really are the negative limits and
really do match `LEGACY_X_LIMIT_MM` / `LEGACY_Y_LIMIT_MM`. ⚠ But extending the pattern to
columns 2 and 3 would get both the **sign and the meaning** wrong: they are strokes, not
limits. That is the same error as reading line 7 as a limit, one column further along, and
line 7 *is* uniform across all four axes where line 8 is not. A table that is regular in one
row is not evidence that the next row is.

The Z figure is worth having on its own terms: **100 mm of lift stroke**, a number this
project did not previously hold.

#### The limits are never sent to either board

The full read set of the limit fields was traced. They reach exactly one kind of use:

```text
ldfld   float64 Form1::c0D7jG9cDo
bge.un  ...                            target past the limit?
stfld   int32 Form1::clb7o45D8W <- 0    stop the motion
LDSTR   "X-超行程"                      "X overtravel"
```

A host-side comparison that blocks the move **before the datagram is built**. No command in
any band carries a limit: `D67xwAHpP` sends 23 parameter datagrams — scales, initial stop
positions, speeds, accelerations — and not one of them is a limit.

⚠ So the boards accept any target. The soft limit exists only in whatever software drives
them, and if this project's software replaces the vendor's, the only thing between a wrong
number and a mechanical end stop is a comparison we write, with nothing behind it. Recorded
as `SafetyResidual::NoControllerSideTravelLimit` and in `docs/SAFETY-RESIDUALS.md` — it is a
reason to write that check carefully, not a reason to skip it.

On this machine the shipped values do not violate anything: the twelve nozzles span
−441.42…−149.74 mm inside a −660 mm envelope.

#### The three unopened bands, probably

Now that `61S`/`62S` is confirmed as `初速度` (initial speed, line 3's neighbours), the
remaining bands 71–74, 81–82 and 91–92 are almost certainly `高速度` (line 4), `加速度`
(line 5) and `复位速度` (line 6) — the config's own next three rows. Not needed to command a
nozzle; the answer is there when a full parameter upload is.


### 10.17 The board streams at rest, and the cost of believing otherwise (2026-09-12)

Captured on the machine, with nothing moving:

```text
16:12:13.612904 enp2s0 In  IP 192.168.1.116.1000 > 192.168.1.106.6666: UDP, length 58
16:12:13.633786 …  (every 20.9 ms, 144 frames in 3 s)
payload:  x,0,0,s,\0\0\0…
```

**~48 Hz, continuously, at rest.** §9 of this document says telemetry streams "only while
moving". That is wrong, and it had two consequences worth recording because neither was
obvious until the wire showed it.

#### It cost the operator a working console

`console`'s jog handler drained the socket for up to 4 seconds after each command, breaking
early on the `d` move-complete marker or on a read timeout. With a board that never goes
quiet, neither exit is ever reached: the loop runs the full 4 seconds, **holding the state
lock**, while the page polls status every 2 seconds. Every poll queued behind every jog and
the console stopped answering at all. From the room it looked like nothing was reaching the
machine; in fact nothing was leaving the console.

A jog now takes 25 ms instead of 4 000. Receiving belongs on its own thread
(`MachineLink::try_clone_socket`), and the command path sends and returns.

#### It cost us a safety precaution we did not need

The capture plan said: command a small blind move first, because position cannot be read at
rest. On a machine whose boards enforce no travel limit, "move first to find out where you
are" is the worst available order of operations — and it was never necessary. The position
is on the wire the whole time.

The console now shows the **board's own** position rather than a count of what it commanded,
and says which of the two it is showing. An accumulator only knows about its own commands
and drifts the moment anything else moves the gantry; it is now the fallback for when the
board has not been heard from, and that state is displayed rather than shown as zero.

⚠ `x,0,0,s` is what this machine reports today. Whether that means the gantry is physically
at its origin, or that the board reports zero until it has been homed, is **not** settled by
this capture. Do not read the first number off this stream as a homed position.


### 10.18 The `复位` reset button, step for step (2026-09-12)

The machine was sending correct jog datagrams and not moving. This is the most likely
reason, and it came out of the IL rather than off the wire.

#### Finding the button took ruling out two decoys

The fifty-odd methods that *display* `设备正在复位` are the ones **blocked by** a reset, not
the button. Working from both sides gave two writers, and the first one found was not it:
`uL8oGpxYBt` is `校正原点` (origin calibration by camera), which itself refuses unless the
machine is already at its origin (`机头不在原点，请先复位!`) and clears the flag rather than
setting it. The button is `e4XhU3vdfu`, named `button复位`, captioned `复位` → `c95pJlefH`.

#### Preconditions, each returning with a dialog

| guard | message |
|---|---|
| `XLq7g44Fyy` falsy | `设备已断开，请检查` — lower board disconnected |
| `CpfEw46JMR` falsy | `请先登录！` — **must be logged in** |
| `DQZ8LY73Gh == 1` | `设备正在自动贴装…` — placing |
| `aVGwKD98Oa` true | `设备处于暂停状态…` — paused |
| `clb7o45D8W == 1` | `设备正在执行命令…` — busy |

⚠ The login gate matters for anything read off a capture: **without a login the vendor
software sends nothing**, so a capture taken from an un-logged-in session contains no reset.

#### The sequence — sixteen datagrams

```text
1025k     :2000    upper camera LED off
10190q    :1000    lower camera LED on
10188q    :1000    vacuum pump ON
          Thread.Sleep(5)
001q      :2000    ; sleep 5
002q      :2000    ; sleep 5
   …  through 0012q, twelve in all, each followed by the same pause
          … UI state changes …
101w      :2000    <- the last instruction before `ret`
```

Two things to hold on to. The twelve are the **`q`** half of the on/off pair, so this
switches twelve outputs **on** before the home — it is not a shutdown, and reading it as
one would invert it. And `101w` goes out with all twelve already energised, so any reading
of `101w` has to account for that rather than treat it as a standalone command.

#### The related buttons, and the ordering they imply

| button | sends | board |
|---|---|---|
| `Z轴回零` (`rM4IMQyT54`) | `102w`, and nothing else | `:2000` |
| `XY轴回零` (`WP9KWJGpel`) | `10188q`, `001q`…`0012q` (sleep 58), `1025k`, `10190q`, `101g` | `101g` to **`:1000`** |

`101w` and `102w` are head-board commands; `101g` is the gantry's. Same digits, different
letter, different board — the (port, code, letter) rule once more.

**And the ordering is the vendor's own:** `XY轴回零` refuses unless the machine has been
reset and all twelve Z axes are at their origin (`请先复位机器！`, `Z<n>不在原点！`), and if
a Z is below zero it calls the Z-zero handler itself, shows the dialog and returns. Head
first, gantry second. That is the most likely reason a bare X/Y jog does nothing on a
machine that has just been powered on.

#### There is no completion signal, and the flag that should provide one is dead code

`Form1_Load` opens `new UdpClient(0x1a0a)` — port 6666 — and `KkL3BY8uU` receives:

```text
Receive() -> ASCII.GetString()
if (text == "t") text = ""            <- heartbeat, discarded
else Control.Invoke(TanlDPq44, text)
```

So `TanlDPq44` is not only the automatic-cycle dispatcher; it is the **inbound message
handler**, and it is where `pZmnn3wIw8` gets cleared.

⚠ But `u7f77mEoFH`, the "device is resetting" flag that more than fifty methods check, is
**assigned zero at all seven of its write sites and never one**. The guard can never fire.
Only the Z button's own flag is ever set. So the vendor's software has no "resetting" state
at all: after `101w` its handler returns immediately, waits for nothing, and the operator
can press another button while twelve axes are still moving. Anything reproducing this
sequence gets no completion signal from the original design and must decide for itself what
"finished" means.

#### What is decoded and what is inferred

The payloads and their order are **read**. That `101w` is a homing command is **inferred**
— from its position as the button's last act, and from the XY-home button afterwards
requiring the head to be at its origin. The IL cannot prove it. Homing would drive twelve
axes toward their limits at a speed taken from line 6 of the config (`900`), which is
itself only read, on a machine where no controller enforces a travel limit.

`smt_link::udp::vendor_reset_sequence()` carries the steps with their boards and pauses,
and the console offers the three buttons behind arming plus their own confirmation. Neither
guesses: they send what the vendor sends, in the vendor's order, and say plainly which part
of that is decoded and which is inferred.


### 10.19 The receiver, and the reset sequence confirmed complete (2026-09-12)

#### Nothing is missing from §10.18's sixteen datagrams

The "UI state changes" §10.18 glossed over, between the twelve `00<n>q` and `101w`, include
`tdEsqv6PlT = 0` at `IL_0473`. It is a **host-side display flag**, not a datagram — the gate
that the vendor's whole telemetry parse and echo sit behind. So the sequence is sixteen
datagrams and no more, and the order is as recorded.

⚠ **This paragraph said "are one assignment". That was wrong** — see §10.24, which found a
second one in the same handler: `c95pJlefH` also zeroes `gsM7YEfnQb`, the placement
program's current-row pointer. The datagram count is unaffected and the sixteen stand; what
was wrong is the claim of completeness about the host-side state, and the assignment that
was missed turns out to matter more than the one that was found. The heading above is left
as written, because "nothing is missing from the sixteen datagrams" is still true and the
error was in the sentence, not the finding.

That it is set immediately before `101w` is itself evidence for the homing reading: the
vendor turns the position display **on** in the instruction before the command, which is
what you do when you are about to watch something move.

#### The receiver

```text
Form1_Load:  L4Mij4ga5N = new UdpClient(0x1a0a)       port 6666, IPAddress.Any
KkL3BY8uU:   Receive(ref any) -> ASCII.GetString()
             if (msg == "t") msg = ""                  heartbeat, discarded
             else Control.Invoke(TanlDPq44, msg)
```

⚠ It binds `IPAddress.Any, 0` and **never checks the sender**. Both boards are accepted on
one socket and nothing distinguishes them. `MachineLink::recv_from` reports which board a
datagram came from and returns `None` for neither — a distinction the original does not
draw, and one that matters because the two boards share this port.

#### The position line converts by dividing

```text
x,<Xpulses>,<Ypulses>,s

textBoxX.Text = (Xpulses / QsDsumaT9L + Ug08k4gecb).ToString("f2")
textBoxY.Text = (Ypulses / C98sruTIGY + kJ08B4CGaQ).ToString("f2")
```

Division, and a per-axis offset that the jog-stop handlers (`HnHVZ7uw9`, `LVxy02ldg`) zero.
So immediately after a jog stops the relation is exactly `mm = pulses / scale`, which is
what `parse_telemetry` computes. The two agree there and only there; anywhere else the
offset is live and ours is not.

#### The finding that reopens the biggest gap

Conversion sites inside `TanlDPq44`:

| scale | divides (inbound) | multiplies (outbound) |
|---|---|---|
| `QsDsumaT9L` (X) | 57 | 277 |
| `C98sruTIGY` (Y) | 54 | 265 |
| `V3LshEnSL2` (Z lift) | **172** | 180 |
| `GuHs3EeUj1` (rotation) | **0** | 4187 |

**The Z lift reports back.** That is the axis this project has called its worst gap — read
from a config file, never checked by anything, and the one that moves toward the board. It
turns out to be **passively measurable**: command a known Z distance, read the pulses the
board reports, and the scale falls out without trusting the config at all.

⚠ The rotation does not. Zero inbound conversion sites means nothing on the wire carries an
angle back, so `GuHs3EeUj1` can only ever be measured by watching the nozzle physically
turn.

#### The 36 inbound words

```text
x+  x-  y+  y-
z1 … z12
A  B  D  P  Z  KK  OK  Ca  Cb  Cc
d  f  k  p  by  bc  bk  jt  ok  cf1
```

`z1`…`z12` are per-nozzle "Z reached zero" completions — `z1`'s handler clears the
in-flight command flag, zeroes nozzle 1's Z position and turns its button green. So the
loop `102w` → motion → `z1`…`z12` closes. The other 24 have no decoded meaning; `parse_inbound`
carries them verbatim rather than dropping them.

#### The vendor's own status box, and why a listener still beats it

`W33rcUwOt5` is named `textBoxxxx` but is dressed as a label — `ButtonFace` background, no
border, bold italic 微软雅黑 — on the main tab, initial text `主控未链接!` ("main controller
not linked!"). It shows the **raw text of the last inbound message**, and its `TextChanged`
handler is an empty stub, so nothing is logged anywhere.

That makes it a quick way to see what a message looks like and a poor way to collect them:
it keeps only the most recent, and at 48 Hz most are gone before they can be read. A
passive listener on 6666 gets all of them and sends nothing — which is also how the
heartbeat can confirm the addresses and ports are right without a single byte leaving the
host.


### 10.20 The parameter upload, and a hypothesis this *appeared* to disprove (2026-09-12)

> ⚠⚠ **The disproof below is wrong, and §10.37 overturns it.** The startup figures are
> correct — `.ctor` and `Form1_Load` really do send zero bytes — but the conclusion drawn
> from them is not. The vendor pushes the whole `:1000` parameter set **in response to the
> board's `ok`**, which is neither of the two methods checked. The hypothesis this section
> declares dead is alive, and it is now the leading explanation for the machine's behaviour.
> The section is left standing because the *shape* of the error is the point: two methods
> were checked, the third was not looked for, and "decisive" was written anyway.

The machine homes and does not stop where it should. The working hypothesis was that the
boards forget their parameters across a power cycle and nobody had re-sent them.

**That hypothesis is wrong, and the evidence is decisive.** ⚠ (It is not — see above.) `D67xwAHpP` is the Click
handler of `Y0ivGbxxBM` — internally `button保持设置参数`, captioned `保存设置` ("save
settings"), on the `12头贴片机运行参数` panel. And:

| method | datagrams to `:1000` | to `:2000` |
|---|---|---|
| `Form1::.ctor` | 0 | 0 |
| `Form1_Load` (`SXcuPpiXV`) | 0 | 0 |

**The vendor's startup sends not one byte**, and `TanlDPq44` never calls the upload either.
If the boards did not persist their parameters, the vendor's own software would be broken
after every boot and the operator would have to press that button each morning. Its
internal name says the same: `保持` is "hold/retain".

⚠ But the inverse is worse, and it still fits the symptom. If a board **keeps** what it was
last told, then whatever is in it stays there indefinitely and *nothing in normal operation
corrects it* — only a person pressing that button. A board holding a wrong or absent stop
position will home and not know where to stop, every time, until somebody re-sends. That is
one press away from being tested.

#### The twenty-three datagrams, with this machine's values

| # | board | payload | what |
|---|---|---|---|
| 1 | `:1000` | `5111333S` | X initial stop position |
| 2 | `:1000` | `5213500S` | Y initial stop position |
| 3 | `:2000` | `50100.00p` | Z pulse equivalent |
| 4–6 | `:2000` | `5110101010p` `5210101010p` `5310101010p` | Z reset, nozzles 1–4 / 5–8 / 9–12 |
| 7–10 | mixed | `6110S` `6210S` `61100p` `6210p` | `初速度` initial speed |
| 11–16 | mixed | `7150S` `7250S` `73400S` `74800S` `71300p` `72100p` | `高速度` high speed |
| 17–20 | mixed | `815S` `825S` `81100p` `8210p` | `加速度` acceleration |
| 21–23 | mixed | `91900S` `92900S` `91300p` | `复位速度` homing speed |

A `catch` around the lot shows `数据发送失败!` ("data send failed").

#### Four things the table hides

**`92<Afsd>p` does not exist.** Every other group uploads four values; the homing group
uploads three. The rotation's homing speed is in the configuration file, is read into the
UI, and then **never reaches a board**. Either the board does not home the rotation at all,
or this is a defect that has been shipping for years. It is recorded, not filled in:
inventing the missing datagram would be guessing at a homing command.

**Only two of the twenty-three are scaled.** `51S` and `52S` are multiplied by their axis's
pulse equivalent and formatted `f0`; the other twenty-one are the **raw text** of their text
box. So `71300p` carries `300` exactly as the file writes it.

**Same prefix, two meanings — the fourth instance.** `51S` on `:1000` is the X stop
position; `51p` on `:2000` is the first Z-reset group. So are `52`, `61`, `71`, `81`, `91`.
The key is the triple (port, code, letter), never the digits.

**The pauses are not uniform, and a rule nearly explains them.** Seven of the twenty-two
gaps carry no pause. The rule: *pause between two consecutive sends to the **same** board,
none when the next crosses to the other* — which makes physical sense (two sockets, two
destinations, independent queues) and also explains the other sequences, whose 58 ms and
38 ms both sit between same-board pairs.

⚠ It holds for **twenty of the twenty-two** gaps here and fails at exactly two: steps 2→3
(`:1000` → `:2000`) and 6→7 (`:2000` → `:1000`) carry a pause where the rule predicts none.
Either those two rows of the trace are mis-transcribed or the rule has exceptions, and that
is not decidable from here.

So `ParameterUpload::steps()` encodes the **observed pattern**, not the rule, and a test
asserts both — the literal pauses *and* the two places the rule disagrees — so that nobody
tidies the table into the rule and silently drops them. Being wrong toward a longer pause
costs 8 ms; being wrong toward a shorter one risks a datagram the board never sees, and
this is the sequence that tells it where to stop.

The delay *value* still has no rule: 8, 38 and 58 ms in three different sequences.

#### One number worth looking at twice

`91900S` / `92900S` — the X and Y **homing** speeds are `900`, against `50` for their high
speed. An order of magnitude and a bit more. That may be normal for this machine's units,
and it may be why a homing that does not stop where expected travels as far as it does.
⚠ It cannot be settled from the IL; it is flagged because it is the largest speed in the
table and it governs the one motion currently misbehaving, on a machine where line 8 proved
no controller enforces a travel limit.

⚠⚠ **"It changes no motion by itself" was the original last line of this section, and it
was false.** Sent on the machine the same day, the full upload drove the nozzles down more
than 15 mm and they were still descending when the operator stopped it. The three
`51p`/`52p`/`53p` frames are the suspects: read as *Z reset parameters* from a field named
`zfw`, they behave like a *Z reset command*. See the incident entry in
`docs/SAFETY-RESIDUALS.md`.

`ParameterUpload::steps_without_z_reset()` returns the other twenty and the console offers
only those — as **not implicated**, not as safe. Nothing in that sequence has been shown to
be inert, and the machine has now demonstrated once that a frame read as a parameter can be
a command.


### 10.21 Feeders, per-nozzle valves and the conveyor (2026-09-13)

Read out of the IL on the shop's own laptop. Three of the four gaps this document has
called blockers for half the machine close here, and one of them **corrects `CLAUDE.md`**.

Nothing in this section was sent to the machine to learn it.

#### The feeder advance — and it is on the *lower* board

```text
"01" + <feeder> + "k"      →  :1000
Sleep(间隔时间)                        the feeder row's own interval column
"01" + <feeder> + "q"      →  :1000
Sleep(间隔时间)
"01" + <feeder> + "k"      →  :1000
```

A solenoid pulsed off → on → off. The feeder number comes from `X6swdymgbo`; the interval
comes from `dataGridViewfd`'s `间隔时间` column — **per feeder, from the grid, not from the
configuration file**. So there is no default interval to supply and none is invented.

⚠ **`CLAUDE.md` says the head board owns the feeders. It does not.** Every one of these
datagrams goes to `192.168.1.116:1000`, the gantry link. That line has been in the project
brief since 2026-09-12, where it arrived as the owner's reading of the split and was never
checked. The IL checks it: feeders are on `xy`. Corrected in `CLAUDE.md`, and left visible
here, because the same brief's *unconfirmed* readings — the conveyor rails, for one — are
still unconfirmed.

⚠ **This paragraph first said both feeder kinds send the same three datagrams.** They do
not — see §10.22, written the same day from the same laptop. The pneumatic sequence above is
correct as it stands; the electric one is a superset, and `feeder_advance_sequence` now takes
a [`FeederKind`] and refuses the electric one by name.

⚠ The repeat behaviour behind the grid's `fd连打` column — checked against `True`, diverting
into `qO5xgmqilr` — is **not** opened. The encoder emits one stroke and says so.

#### The per-nozzle valves — `00<n>q` / `00<n>k` on the head board

Twenty-four outputs, `001`…`0024`, all to `:2000`. Confirmed from the UI rather than
inferred: two buttons captioned `开真空` ("open vacuum") — `button开真空` and `button6` —
each send all twenty-four frames.

⚠ **Twenty-four outputs and twelve nozzles invites "vacuum and blow, one pair per nozzle".**
That would fit. Fitting is not knowing, and this document has already had to withdraw one
inference built on a count matching (§10.8, the twelve-slot speed array read as the twelve
nozzles). The valve→nozzle map is **not** established. `ValveIndex` numbers the outputs and
refuses to name them.

⚠ **This is the (port, code, letter) rule at its sharpest yet.** On `:2000` under code `00`:

| frame | meaning |
|---|---|
| `001A` | nozzle 1's lift, **1 step** |
| `001q` | valve 1 **on** |

Same port, same code, middle field a step count in one and an output number in the other,
and only the trailing letter tells them apart. An encoder that keyed on `00` would send a
valve number to a motor. There is a test asserting exactly this pair.

The pump stays where it was: `10188q` / `10188k` on `:1000`, and the vendor's own strings
`真空泵打开` / `真空泵关闭` sit beside it. ⚠ Those two are **button captions** bound for
`set_Text`, not descriptions of the datagram, and reading them as descriptions inverted the
pump's polarity in this document for a day — see §10.36.

#### The conveyor

| vendor button | handler | datagram | board |
|---|---|---|---|
| `手动进板` — manual board in | `QqjGDMCpf` | `102D` | `:1000` |
| `手动出板` — manual board out | `Sq9mP5JFf` | `101D` | `:1000` |
| `打开夹板气缸` — open the clamp cylinder | `HaRbhix5G` | `10182k` then `10182q` | `:1000` |

⚠ The clamp pair is recorded **literally and not interpreted**. Under the `q` = on / `k` =
off reading established in §10.7, this is off-then-on — so a button captioned "open" leaves
the output energised. Either the caption or the polarity reading is loose. Guessing which
would put a wrong note on a **clamp**, an actuator that closes on whatever is between its
jaws, so neither is guessed.

`调节轨道` (rail-width adjustment, `It1dyKDBuC`) is **not** opened, and `自动出板` is a
CheckBox rather than a button, so it commands nothing by itself. The rail-width command
shape from §9.6 — `10<signed units>B` on `:1000` — still has no board-size→width mapping.

#### What is left for the vendor

Three items, and note that every one of them is now a question about **meaning**, not about
a command:

1. The valve number → nozzle map: which of `001`…`0024` is nozzle 3's vacuum, which is blow.
2. What actually differs between `气动飞达` and `电动飞达`, given an identical wire command.
3. Whether either board keeps its parameters in NVRAM — open since §10.20 disproved the
   "they forget across a power cycle" hypothesis without settling the positive claim.

#### A note on where to look

`docs/VENDOR-REQUEST.md` lives in **this** repository (`QodeXcli/smt-linux`), not in the
decode working tree. And the "Signal log" in the console is **this project's** instrument,
not a vendor feature — there is no `信号` string in the vendor's 3 766-entry table because
the vendor never built one. Their nearest thing is `W33rcUwOt5`, the box that shows the raw
text of the last inbound message and logs nothing, which §10.19 describes.


### 10.22 The two feeder kinds differ, and §10.21 said they did not (2026-09-13)

Written hours after §10.21, from the same laptop, correcting it.

§10.21 recorded that `气动飞达` and `电动飞达` "send the same three datagrams" and that
"whatever distinguishes them lives elsewhere in that branch". **The difference is in the
wire command**, and it is a whole second family.

#### The counts

```text
气动飞达  (pneumatic)   3 sites   →   prefix 01 only
电动飞达  (electric)    4 sites   →   prefixes 01 and 12 (three of the four)
```

One electric site (`IL_3048e`) carries only `01`.

#### The electric advance, interleaved

```text
01<feeder>k   sleep(间隔时间)
01<feeder>q   sleep(间隔时间)
01<feeder>k   sleep(间隔时间)
01<feeder>q
              <- caissGFvWq computed here, from dataGridView1
12<caiss>k    sleep(间隔时间)
12<caiss>q    sleep(间隔时间)
12<caiss>k    sleep(间隔时间)
12<caiss>q    sleep(间隔时间)
01<feeder>k   sleep(间隔时间)
01<feeder>q
              <- recomputed
12<caiss>k    sleep(间隔时间)
12<caiss>q
```

The two families are **interleaved, not concatenated**, and both take their gap from the
same `间隔时间` column of the feeder row.

#### The argument is the point

```text
01 + X6swdymgbo  + k/q      the feeder number
12 + caissGFvWq  + k/q      something else entirely
```

`caissGFvWq` is computed immediately before use from `dataGridView1` and `gsM7YEfnQb` — the
**component** table, not the feeder table — and it is **recomputed between the groups**. So
within a single advance it may or may not hold the same value twice, and nothing read so far
says which.

#### What is established, and what is not

Established from the IL: the `12` prefix exists, only in the electric branch, and its
argument comes from a different source than the feeder number.

⚠ **Not** established: that this is a two-phase stepper. "A pulse, B pulse, A pulse, B
pulse" is the shape a two-phase drive or a two-coil mechanism needs, and that reading is
offered as a reading. It is exactly the kind of fit this document has had to withdraw twice
(§10.8's twelve slots, §10.9's `F` table), so it is written down as an interpretation and
not carried into the code.

#### The consequence in the code

`feeder_advance_sequence` takes a `FeederKind` and returns `None` for
`FeederKind::Electric`. Emitting the sequence with one fixed `m` would be guessing at a
stepper's phase order on an output nobody has identified. Refusing costs an electric feeder
that does not advance; guessing costs an electric feeder driven with the wrong pattern.

⚠ And this is a correction of *this project's* code within hours of writing it, which is the
argument for the discipline rather than against it: the version that took no feeder kind
would have advanced an electric feeder with a third of its datagrams and reported success.

#### For the vendor list

A new item nobody knew to ask for:

> What are `12<n>k` / `12<n>q` on port 1000, and what does `n` index? Only electric feeders
> use it, and its number is not the feeder number.

And a sharpened one: when asking about the feeder advance, ask for **both kinds** and ask
explicitly how many channels an electric feeder needs.

⚠ `caissGFvWq` has not been followed to its `dataGridView1` column. Doing so would probably
settle what `12` means without asking the vendor at all — the same way §10.10's lead closed
the three scale factors.


### 10.23 `caissGFvWq` is a counter, not an index (2026-09-13)

§10.22 left one lead: follow `caissGFvWq` to its `dataGridView1` column. Followed, and it
turns out not to be a column at all.

#### The placement grid's columns, in full

```text
0  行数     row number
1  元件名   part name
2  X轴
3  Y轴
4  角度     angle
5  飞达号   feeder number
6  吸嘴号   nozzle number
7  分组     group          <- the column that gets counted
8  补偿     compensation
9  运行     run
```

⚠ This **independently confirms** `smt_job::placement::PlaceColumns`, whose 吸嘴号 / 分组 /
角度补偿 reading came from a photograph of the vendor's UI (`docs/VENDOR-APP-FEATURES.md`
§2.2). A screenshot and a decompiled grid definition are about as unrelated as two sources
get, and they agree column for column.

#### What is actually computed

```text
while (i + 1 < rows.Count) {
    if (rows[i].Cells[7] != rows[i + 1].Cells[7]) break;   // 分组 changed
    caissGFvWq++;
    i++;
    if (i >= 12 + gsM7YEfnQb) break;                       // a start offset
}
if (caissGFvWq > 12) caissGFvWq = 12;

send "12" + caissGFvWq + "k"
```

**The run length of consecutive rows sharing a group, clamped to twelve.** Twelve is the
head count, so no pick batch exceeds one trip's worth of nozzles.

So the two feeder kinds differ like this:

```text
pneumatic:  01<feeder>k/q                one solenoid, pulsed per part
electric:   01<feeder>k/q                the same
          + 12<group size>k/q            a second channel: "how many in this batch"
```

An electric feeder is told *how many parts are wanted* instead of being pulsed once per
part. The `01` channel still goes out — plausibly the trigger, with `12` the quantity.

#### ⚠ The off-by-one this exposes, and why the code refuses to hide it

The counter's **initial value is not in the listing above.** The loop body runs `N − 1`
times for a batch of `N` equal rows, so:

| initial value | a batch of one part sends |
|---|---|
| 1 | `121` |
| 0 | `120` |

A batch of one is the commonest batch there is, and it is exactly the case that tells the
two apart. `PickGroupCount::new` refuses `0` — not as generic input hygiene, but so that
the unresolved convention cannot pass silently onto the wire while looking like a valid
frame.

#### ⚠ What is interpretation, again

"The `01` channel is the trigger and `12` is the quantity" **fits** and is not established.
Nor is the shape of a single advance: §10.22's listing spans three of the four electric call
sites, and which of them constitute one advance has not been read. The `12` value is
recomputed between them and can legitimately differ.

`feeder_advance_sequence` therefore still refuses `FeederKind::Electric` — but for a
narrower and nameable reason than in §10.22. Not "the value is unknown": the value is known
and `encode_feeder_group_count` emits it. **The sequence boundaries are unknown.**

#### `gsM7YEfnQb`

The loop's second exit is `i >= 12 + gsM7YEfnQb` — a start offset into the grid. Not
followed. Its role is where the scan begins, not what the command means, so it does not
gate anything here.

#### For the vendor list

The §10.22 question is answered and a sharper one replaces it:

> For an electric feeder, is `12<n>` a number of **advance steps** or a number of **parts to
> prepare**? And is the `01` channel still required alongside it, or is `12` sufficient on
> its own?

The IL can show that both are sent and interleaved. It cannot show which the **board**
actually needs — that is a question about the controller, and no amount of reading the host
will answer it.

#### One consequence for this project's own planner

`分组` means the placement program **arrives already batched** into groups of at most
twelve. If `smt-app` reproduces the pick-place cycle, that batching is an **input read from
column 7**, not something to compute. `smt_job::fetch` currently emits one pick-place per
step and says so in its own documentation; this is the column that closes that gap, and the
vendor's clamp is the reason the batch size limit is twelve rather than a tuning choice.


### 10.24 `gsM7YEfnQb` is the program's current-row pointer — and `复位` clears it (2026-09-13)

§10.23 left `gsM7YEfnQb` as "a start offset, not followed". Followed.

#### What it is

```text
.field private int32 gsM7YEfnQb        539 references
```

After each load:

| use | count |
|---|---|
| `Rows.get_Item(int32)` — as a row index | 255 |
| `get_Cells` | 247 |
| `sub` / `add` — stepping back and forth | 68 / 38 |

and on which grid:

| grid | count |
|---|---|
| `dataGridView1` — the placement program | 175 |
| `dataGridViewbu` | 99 |
| `dataGridViewfd` — the feeder table | 15 |

The naming is settled by its writers rather than by its uses. Two methods give it an
arbitrary value through `Int32.Parse`, and one of them is `e37IOrDLZA`, the handler of
**`button从当前行运行`** — "run from the current row". The other is `kN7fRC9YYd`, behind
`启动接驳台` — "start the transfer table".

So: **the current-row pointer into the placement program.**

That closes §10.23's loop bound. `if (i >= 12 + gsM7YEfnQb) break` starts the scan at the
current row and counts at most twelve rows forward — "how many consecutive parts from here
share this `分组`, up to twelve". The two bounds say the same thing two ways: `caissGFvWq >
12` absolutely, `i >= 12 + gsM7YEfnQb` relative to the start. Redundant, and both present.

#### ⚠ The finding that changes a contract: reset discards program position

Eleven methods zero it, and they are exactly the restart points:

```text
c95pJlefH    复位        reset
rM4IMQyT54   Z轴回零     Z axes to zero
uL8oGpxYBt   校正原点    origin calibration
jSMgVMDqrk, mWVokBs9QR, Tj4d1BIEHR, EwVYZiR5ZC,
TrMYKINGeP, NX0Yh2USrc, cVKDU2GxPN
TanlDPq44    27 sites
```

**`复位` is not only sixteen datagrams.** It also throws away the host's record of where in
the program the machine was. That is part of what reset *means* on this machine, and a
reimplementation that sends the sixteen datagrams and keeps its program position has not
reproduced the button — it has built a machine that resumes placing into a board it has just
un-homed.

⚠ `smt_link::udp::vendor_reset_sequence` returns datagrams and **cannot** clear a program
pointer it does not own. The obligation is named in its documentation and belongs to the
caller. It is recorded here because a missing host-side action leaves no trace on the wire:
nothing in a packet capture of a correct reset and an incorrect one would differ.

#### And a second one: the machine can start mid-program

`启动接驳台` ("start the transfer table") *sets* the pointer rather than zeroing it. So the
vendor's design assumes a board can arrive from an upstream machine with part of it already
placed, and the run begins at a given row. That is the inline case
`smt_contract::conveyor.rs` models as the SMEMA-style handshake, and it says the pointer is
an **input** to a run, not only an internal cursor.

#### What is not established

⚠ Which `TextBox` feeds the number to `e37IOrDLZA` was not extracted — the `Int32.Parse`
there arrives through an indirection. It does not gate anything above: the pointer's
identity rests on 255 uses as a row index and on the caption of the button that writes it,
not on which control the operator types into.

⚠ `dataGridViewbu` — 99 uses, the second most indexed grid — has not been identified at all.


### 10.25 What the vendor requires before a placement run (2026-09-13)

`e37IOrDLZA`, the handler of `button从当前行运行` ("run from the current row"), 469 lines of
IL. §10.24 identified it as the method that writes the program pointer; this is what it does
before writing it.

#### Where the number comes from

```text
IL_05fa:  ldfld    TextBox Form1::'textBox当前行'
IL_05ff:  get_Text()
IL_0604:  call     int32 Int32::Parse(string)      <- Parse, not TryParse
IL_0609:  stfld    int32 Form1::gsM7YEfnQb
```

The designer's Chinese name survived the obfuscator: `textBox当前行`, "current row".

⚠ And there is **no `try` anywhere in the method before that line**, so an empty box or a
non-numeric one raises an unhandled `FormatException`. That is the *opposite* of the pattern
everywhere else in this binary, where `TryParse(…); pop` silently yields zero (§10.14). Here
it fails loudly. Loud is better for this particular field — but it is the third distinct
validation discipline found in one program, which is worth knowing before trusting any of
its inputs.

#### The precondition chain — the longest guard in the binary

In order, before the pointer is set:

| guard | message / meaning |
|---|---|
| `DQZ8LY73Gh == 1` | already running the automatic placement cycle |
| `aVGwKD98Oa` | in the paused state |
| | `请先复位机器！` — **reset the machine first** |
| | `限位报警…` — limit alarm |
| `XLq7g44Fyy` | lower board (`下主板`) network |
| `x2k7KxgQeQ` | `请打开网络！` — upper board network |
| `CpfEw46JMR` | `请先登录！` — log in first |
| Z1…Z12 at origin? | if not: calls `rM4IMQyT54(null, null)`, shows a dialog, returns |
| | `请先复位机器！` — **again** |
| `u7f77mEoFH` | `设备正在复位` — the machine is resetting |
| `pZmnn3wIw8` | `贴头正在复位` — the head is resetting |

Then one datagram — `10190q`, the lower camera's LED — and three confirmation dialogs:

```text
有贴片待补，是否先补贴      there are parts left to place; do those first?
是否清空补料区数据          clear the rework-area data?
是否从当前行开始贴片        start placing from the current row?
```

Only after the third is the pointer written and `rGmQGKm0Z` — the actual placement cycle —
called.

#### ⚠ A UI handler that moves the machine as a side effect, again

If any nozzle is not at its origin, this handler **calls `rM4IMQyT54(null, null)` itself** —
which sends `102w` and homes the twelve Z axes — then shows a dialog and returns. An
operator who pressed "run from the current row" and is reading an error message has, by that
point, already started a homing move.

This is the **second** instance of the pattern §10.11 documented in the purge handler, where
a `CheckedChanged` event would have fired a real valve at startup had a boolean latch not
suppressed it. Two different handlers, the same shape: the machine moves out of a control's
event path rather than out of a commanded operation.

`smt-app` has no equivalent path by construction — commands originate in the planner and pass
`smt_contract::degraded::admits`, never in a control's change notification. That separation
was a design decision before either of these was found; it now has two concrete vendor
examples behind it rather than a principle.

#### `请先复位机器！` is checked twice

Once at the top, once after the Z-origin loop. The vendor's own software treats **reset as a
hard precondition for any placement**, not as a convenience. That matches what the owner
described from the floor: until homing completes, other commands are refused.

#### What this says about our gates

⚠ `smt_app::gates` checks readiness of the **plan and the data** — limits authoritative,
cycle parameters consistent, profile blockers, plan ready, residuals acknowledged, transport
configured. The vendor's chain checks the **machine's state right now** — homed, not already
running, not paused, both links up, no limit alarm, not mid-reset.

Those are complementary, and ours is missing the whole second half. The gap is named in
`smt-app/src/gates.rs` rather than filled here: adding gate inputs that nothing populates
would make the report claim checks it does not perform, which is the exact failure the gates
exist to prevent.

#### Not opened

`rGmQGKm0Z`, the placement cycle itself. That is the method that turns a job into motion, and
it is the natural next one.


### 10.26 `手动启动` — the start of a placement cycle (2026-09-13)

`rGmQGKm0Z` is the Click handler of `手动启动` ("manual start"), internally `button开始`.
Three other methods call it: `e37IOrDLZA` (§10.25), `m2MKT1upNN` and `Tj4d1BIEHR`.

#### The preconditions, and a third instance of the same shape

```text
XLq7g44Fyy && x2k7KxgQeQ  ->  请打开网络！              both boards
CpfEw46JMR                ->  请先登录！
                          ->  正在测试元件模板，请先抛料  testing a part template
                          ->  限位报警，请先复位解除报警  limit alarm
Z1..Z12 at origin?        ->  if not: calls rM4IMQyT54, dialog, return
                          ->  请先复位机器！
u7f77mEoFH / pZmnn3wIw8   ->  mid-reset
```

⚠ **This is the third handler that calls `rM4IMQyT54` itself** — sending `102w` and homing
twelve Z axes — before showing a dialog and returning. `WP9KWJGpel`, `e37IOrDLZA` and now
`rGmQGKm0Z`. Together with §10.11's purge-at-startup, four places where the vendor's UI
moves or actuates the machine out of an event path.

#### The sequence

```text
DQZ8LY73Gh = 1                    "automatic placement running" set

10188k    :1000    sleep 8        vacuum pump OFF
1025q     :2000    sleep 8        upper camera LED on
                   sleep 8
  ... Mark template + flight calibration data loaded here ...
  当前行数据不全，请检查!            current row's data incomplete
  打开Mark点模板失败...
  打开飞行标定数据失败...

10186k    :1000    sleep 8
10187q    :1000    sleep 8
10185q    :1000    sleep 8
101r      :2000
101r      :1000

aVGwKD98Oa = 0                    pause flag cleared
```

⚠ **Seven sends are listed; the source report's summary said eight.** The bare
`Thread.Sleep(8)` sits exactly where the template loading happens, so either a send was
elided there or the summary counted the sleep. `vendor_start_sequence` emits the seven that
can be read and says so. A single capture of this button settles it.

#### Three things worth pulling out

**`101r` goes to both boards, back to back, with no pause.** That fits the gap rule — the
vendor pauses only between frames to the *same* board — and it is the first datagram found
that both controllers must hear. ⚠ "Start / run" is read from its position as the sequence's
last act. That is an inference from position, the same kind `101w` rests on, and it is not
confirmed.

**The vacuum pump goes OFF at the start of a cycle.** `10188k` is the first datagram here,
and `复位` sends `10188q` on the same pump. The two buttons leave it in opposite states.
Recorded, not reconciled — there is a test asserting both, so nobody can tidy one to match
the other.

⚠ **`10185q`, `10186k`, `10187q` have no decoded meaning at all.** Not in any parameter
band, not in the valve family, unnamed anywhere. The encoder emits them because the vendor
does.

#### The three buttons, complete

```text
复位          c95pJlefH    16 datagrams, ends 101w        -> homing
从当前行运行   e37IOrDLZA   sets the row pointer           -> calls rGmQGKm0Z
手动启动      rGmQGKm0Z    7 datagrams, ends 101r x2      -> placement begins
```

All three, plus `WP9KWJGpel`, carry the same twelve-Z guard.

#### ⚠ What this does and does **not** explain about the machine's behaviour

The source report drew a line from the twelve-Z guard to the owner's symptom — "afterwards
the commands do not work". **That line holds for the vendor's software and not for ours**,
and the difference is worth stating precisely rather than accepting a satisfying answer:

- **The guard is host-side.** It lives in the vendor's handlers. This project's console has
  no such guard, so it cannot be what silently swallows a jog sent from our console. A
  symptom seen on our console is not explained by a check in software that is not running.

- **What it does establish is sharper, and it is a fact about the wire.** The vendor's own
  X/Y jog handlers refuse to move unless all twelve Z axes report origin. So **the vendor
  never sends an X/Y jog while the head is off origin** — and that is a combination this
  console can produce and their software cannot. If either board has any state around it, we
  are the first to drive it there.

That is a hypothesis with a test, and the test costs nothing: home the head with `102w`,
wait for `z1`…`z12`, and only then jog. If jogs stop stalling, the board has a state the
vendor's guard was hiding. If they still stall, this is not it, and the hypothesis is spent
rather than left to linger.

⚠ It is written down as a hypothesis because that is what it is. The satisfying version —
"the twelve-Z guard explains the stall" — is wrong about which software is running, and a
wrong explanation that fits the symptom is worse than an open question, because nobody looks
further.

#### Still open, and unchanged since it was first asked

What makes the board emit `z1`…`z12`, and the reset-complete block in `TanlDPq44` reached by
fall-through. Both need a fresh session on the IL.


### 10.27 `ok` reaches the reset-complete block (2026-09-13)

> ⚠ **The title of this section said "`ok` is reset-complete", and that is wrong** — §10.38
> corrects it. `ok` is the **gantry board's link-up handshake**; it reaches the clearing block
> by falling through, which is what this section found and got right. `p` is the message that
> *means* a reset finished. Everything below about the block itself stands; the name on the
> message does not.

The reset-complete block in `TanlDPq44` has been open since §10.18 wrote down the sixteen
datagrams: no jump targets it, so it is reached by fall-through from the end of a `catch`,
and which inbound message gets there was unknown.

**It is `ok`, in lower case.**

```text
KkL3BY8uU        Receive() on UDP 6666
                 msg == "t"  ->  discarded
                 else Control.Invoke(TanlDPq44, msg)

TanlDPq44        IL_1084:  msg == "ok"
                 IL_1089:  brtrue IL_eb48d
                     |
                 IL_eb48d ...  (the case body, with its own try/catch)
                     |  fall-through
                 IL_eba48:  if (OLtNK6Gbbf.Checked)  goto IL_ebb5d
                 IL_eba5e:  if (tdEsqv6PlT != 0)     goto IL_ec382
                     |
                 IL_eba64:  clb7o45D8W = 0      "a command is in flight" cleared
                            LnT8tRhMfC = true
                            u7f77mEoFH = 0      设备正在复位 cleared
                            pZmnn3wIw8 = 0      贴头正在复位 cleared
                            nCO7uwIuWM = 0
                            Fqv7z4HD5V = false
```

⚠ **`OK` in capitals is a separate case** dispatching to `IL_eacb0`, and it is not decoded.
`parse_inbound` matches case-sensitively and there is a test asserting that `OK` stays an
undecoded word. Folding case would merge two signals the original keeps apart.

#### What closes

```text
c95pJlefH  ->  16 datagrams, ends 101w
   ...the board moves...
board      ->  "ok" on UDP 6666
TanlDPq44  ->  the reset flags clear
```

Until `ok` arrives, `clb7o45D8W` stays 1 — `c95pJlefH` sets it — and the vendor refuses
every subsequent command with `设备正在执行命令，请停止后再执行此操作` and
`贴头正在复位，请稍后！`.

⚠ Even in their software, receiving the word does **not** guarantee the flags clear: two
guards can skip the whole block. `tdEsqv6PlT != 0` is safe on the reset path (`c95pJlefH`
zeroes it), but `OLtNK6Gbbf` is an unidentified checkbox that, if ticked, sends the handler
elsewhere and leaves the flags set. Not followed.

#### ⚠ Again: whose software is this about

The source report read this as the explanation of the owner's symptom — "it homes, does not
stop where it should, and afterwards the commands do not work". The same care §10.26 needed
applies here, and the answer is **different this time**, so it is worth separating the two
halves:

- **The flag stall is host-side and is not ours.** `clb7o45D8W` and `pZmnn3wIw8` live in the
  vendor's `Form1`. This project's console has no such flags and refuses nothing on their
  account. A command ignored by *our* console is not explained by them. That half of the
  reading does not transfer, exactly as in §10.26.

- **But this half does, because `ok` is on the wire.** Whether the board emits it after a
  reset is a fact about the **board**, observable by anything listening on 6666, and it does
  not care which host is running. If it never arrives, the board does not report completion —
  and that is a real finding about the machine rather than about a program.

So the test is worth running, and — unlike the one the report proposed — it needs no vendor
software, which matters because the Windows host was wiped on 2026-09-12:

> In **this** console: press Clear on the signal log, command the reset, and watch the
> **Reset complete (`ok`)** line. It reads "never heard" until the board says the word.

The same run gives the **latency** from `101w` to `ok`, which is the number any timeout in
`MachineLink` needs and which nothing so far has supplied.

#### ⚠ There is no timeout anywhere in the vendor's reset path

Confirmed across the whole path in the IL: nothing bounds the wait for `ok`. If the board
never says it, the vendor's software waits **forever**, with `clb7o45D8W` stuck at 1 and
every button refusing. That is not a tuning value that happens to be large — it is the
absence of the concept.

So the latency number cannot be recovered from the binary at any effort. It exists only in a
capture, and it is the one number a correct implementation of this loop cannot do without:
without it, `MachineLink` does not know when to give up, and copying the vendor's answer
means never giving up. ⚠ A machine that cannot be commanded because a reset silently never
finished is the failure being investigated right now.

#### What entered the code

`Inbound::ResetComplete`, decoded from `ok` and case-sensitive. The console shows it as its
own line with a time since — ⚠ not in the undecoded-word list, which is where `z,<pulses>,s`
was hiding on 2026-09-12 while the nozzles descended. A signal that closes a homing loop
should not have to be spotted in a list.

⚠ This console still does **not** wait for it before accepting the next command. Making it
do so is a behaviour change, not a rename: it would mean a reset can block the operator out
of the machine if the word never comes — which is precisely the failure being investigated.
The signal is surfaced first; what to gate on it is decided after the test above says
whether it arrives at all.


### 10.28 `OLtNK6Gbbf` is vision homing (2026-09-13)

> ⚠ **This section's reading of the control flow was backwards and is corrected in §10.30a.**
> The identification of `OLtNK6Gbbf` as `checkBox使用图像为零点`, and the finding that the
> vision path sends `101r` after `ok` — the lead that actually matters — both stand. What was
> wrong is the claim that the *failure* path strands the flags: the failure path is a `catch`,
> and it is the one that **clears** them. The IL block below is left as it was written so the
> error is legible; read §10.30a before acting on it.

§10.27 left it as "an unidentified checkbox that, if ticked, sends the handler elsewhere".
It is `checkBox使用图像为零点` — **"use the image as the zero point"** — a vision-based
homing option. Fifteen references: the designer, `Form1_Load`, and two reads in
`TanlDPq44`.

#### Two paths out of `"ok"`

```text
IL_eba48:  if (OLtNK6Gbbf.Checked)  ->  IL_ebb5d      the vision path
           else                     ->  IL_eba64      unconditional clear
```

The vision path:

```text
IL_ebc35   "101r"  ->  :1000
IL_ebc3f   leave IL_ec382                    end of a try
IL_ebc4b   brtrue IL_ebd49                   succeeded?
IL_ebc52   clb7o45D8W = 0                    the success branch
IL_ebc59   LnT8tRhMfC = true
IL_ebc60   u7f77mEoFH = 0
IL_ebc67   pZmnn3wIw8 = 0
   ...
IL_ebd5a   "视觉寻零复位失败，请检查曝光值或者重新建立原点模型"
IL_ebd5f   MessageBox::Show
IL_ebd65   leave IL_ec382                    exits, clearing nothing
```

⚠ **Everything in this paragraph was wrong — see §10.30a.** It read `IL_ebc4b` as a
"succeeded?" branch sitting before the clear, and concluded that a failed vision search
strands the flags forever. `IL_ebc4b` is the head of a `catch`, its condition is
`tdEsqv6PlT`, and the clearing is *inside* that catch. The failure path is the one that
cleans up.

#### ⚠ Whose software — for the third time, and the answer is "not ours"

⚠ The "failure mode" this subsection argues about **does not exist**; see §10.30a. The
argument about *whose software* is still worth keeping, because it applies to the corrected
reading exactly as it applied to the wrong one.

That failure mode was believed to be **in the vendor's `Form1`**. The Windows host was wiped
on 2026-09-12 and the owner has been driving the machine from this project's console since.
So the stuck-flag path **cannot** be producing the symptom being investigated today. Three
findings in a row have offered a satisfying match to "afterwards the commands do not work",
and all three are host-side state in a program that is not running.

#### But this one carries something that *does* transfer, and it is the best lead so far

**The vision path sends `101r` to `:1000` in response to `ok`.** That is a datagram, on the
wire, that is part of a reset on this machine whenever the box is ticked — and
`vendor_reset_sequence` does not send it. Ours stops at `101w`.

Now re-read what the owner reported on 2026-09-12, after the move to Ubuntu:

> "when it was Windows it used to go and **stop at the beginning**; now when I press reset it
> does not go and stop at the point designated for it"

⚠ If this machine's homing was vision-assisted, then the **final positioning step is a step
we never send**. `101w` starts the mechanical homing, and `101r` follows once the board
reports `ok`. A reset that ends at `101w` would do exactly what was described: move, and not
stop where it used to.

⚠ This paragraph originally said "the vision search that puts the gantry on its taught origin
runs afterwards, triggered by `101r`". **That was never supported** — see §10.30b. The `.try`
that sends `101r` holds no Halcon call. The lead survives in a narrower form: a datagram the
vendor sends and we do not.

That is a hypothesis about **the wire**, it explains the *original* complaint rather than
the current one, and it does not depend on any vendor software running.

#### The check that settles it, and it needs neither the machine nor Windows

`Form1_Load` reads this checkbox from somewhere — so its state **persists between runs**,
and that somewhere is a file this repository already holds.

⚠ **A candidate, offered as a lead and not as a finding.** `xjsj.txt` — the camera
calibration file — has two standalone booleans:

```text
line  1   20000
line  2   200        <- and o7uxRdff8m, the exposure box, defaults to 200
...
line 11   True       <- a bare boolean in the camera file
line 12   True,1.5,6.4,...   (the 24-value camera block, also in 贴片机运行参数 lines 15-17)
line 14   False
```

A bare boolean in the camera calibration file is where a "use the image as the zero point"
flag would sit, and line 2 matching the exposure default sharpens it. ⚠ **That is a fit, and
this document has withdrawn two inferences built on a fit** (§10.8, §10.9). It is written
down as the thing to check, not as the answer.

**One line of IL settles it**: which file and offset `Form1_Load` loads into
`OLtNK6Gbbf.Checked`. If it is `xjsj.txt` line 11 and that line says `True`, then vision
homing is **on for this machine**, the missing `101r` is the missing stop, and the original
complaint is explained without a packet ever being sent.

#### Two more things worth having

`视觉寻零复位失败，请检查曝光值或者重新建立原点模型` — "vision zero-search reset failed;
check the exposure value or rebuild the origin model". If anyone ever saw that dialog on
this machine, the root cause was found long ago and is not a protocol question at all.

And `o7uxRdff8m`, the exposure textbox with default `200`, feeds `SUv2CGN9bN` to the camera.
Worth holding: a vision homing that fails on exposure is a *calibration* problem wearing a
protocol problem's clothes.

#### What this changes in the code

⚠ `vendor_reset_sequence`'s documentation now says what it is **not**: the sixteen datagrams
are the whole reset only when vision homing is off. With it on, a seventeenth — `101r` to
the gantry — follows the board's `ok`, and this crate does not send it because it does not
yet know whether this machine needs it.


### 10.29 The valve→nozzle map, and the rail-width motor's own scale (2026-09-13)

Two blocking items closed. One of them corrects a number this document has carried since
§9.6, and one of them casts doubt on a value in `smt-contract`.

#### The valve map — uniform, no offset, two banks

Correlating each valve frame with the nearest nozzle-Z position field — whose nozzle
mapping is itself fixed by `rM4IMQyT54`'s twelve fields in order — gives the same answer for
all twenty-four, with no offset:

```text
001  -> nozzle 1        0013 -> nozzle 1
002  -> nozzle 2        0014 -> nozzle 2
 ...                     ...
0012 -> nozzle 12       0024 -> nozzle 12
```

**Two banks of twelve, both in nozzle order.** And they are used differently:

| bank | `k` / `q` counts | who sends it |
|---|---|---|
| A — `001`…`0012` | 90 / 161 | buttons *and* reset *and* the cycle |
| B — `0013`…`0024` | 54 / 54 | **only** `TanlDPq44`, the automatic cycle |

Bank A is lopsided and is what `开真空` drives — so **bank A is the vacuum**. Bank B is
exactly balanced and no button touches it: the signature of something switched on and off in
pairs around an operation.

⚠ A release puff at placement fits bank B. **It is not established.** What is read is its
*address* and its *usage*; what it actuates is not, and this document has withdrawn two
inferences built on a fit already.

⚠ **A correction.** §10.21 said the `开真空` buttons "each send all twenty-four frames".
Twenty-four **distinct strings** is twelve valves × the two letters `q` and `k` — all of them
bank A. They never touch bank B. The count was right and the conclusion drawn from it was
not, which is the same error §10.8 made with the twelve-slot speed array.

#### What entered the code

`ValveIndex`, a bare 1…24, is replaced by `HeadValve { bank, nozzle }`. The index was correct
and useless: it could address a valve without saying whose. `smt-contract`'s pneumatic
interlocks are written **per nozzle**, and a valve command that cannot name its nozzle cannot
be checked against them.

#### The rail width — and a four-fold error

`It1dyKDBuC` is the Click handler of `调节轨道` ("adjust the rail"). It sends nothing itself;
it calls `p032oDU5VJ` (open) or `MFt2KAKgkA` (close), and both build:

```text
"10" + round(mm × SW5slXKh08) + "B"   ->  :1000
```

`SW5slXKh08` is parsed from `textBoxBmc` — **column 4 of line 2** of `贴片机运行参数.txt`,
which this machine holds at **400**. The designer panel that holds that box is captioned
`PCB宽度调节步进电机参数`: "PCB width adjustment stepper motor parameters".

⚠ **§9.6 read the captured `1012800B` as "≈128.00 mm"**, by applying the X/Y scale of 100
pulses/mm to a motor that has its own. At 400 it is **32.00 mm**. A four-fold error, made in
a file whose entire structure is one column per axis precisely because the axes differ.

That also closes `Bmc`, which `docs/run-parameter-file.md` listed as "unused by any command
we have decoded".

#### ⚠ And it carries a delta, not a width — which a test caught

The first version of `encode_rail_width_delta_mm` took an absolute width and enforced the
vendor's `当前宽度不能小于60mm` floor on it. Its own test then refused the captured
`1012800B`, because 12800 pulses is 32 mm and 32 is less than 60.

The test was right. The capture holds **`1012800B` and `10-12800B`** — a matched pair, and no
width is negative. The value on the wire is a **relative movement**. The vendor's two bounds
are checks on the *resulting width*, which the host tracks and the encoder does not know, so
they cannot live in the encoder. `RAIL_WIDTH_MIN_MM` is exported for whoever holds the
current width.

⚠ And as everywhere else: **neither bound reaches a board.** If the caller does not check,
nothing does.

The upper bound is not even expressible yet — `PCB宽度超过轨道行程` compares against a rail
stroke figure this project does not hold. The encoder checks the bound it can and says it
cannot check the other, rather than inventing a stroke.

#### ⚠ The finding that lands on the contract layer: `gdsj.txt`

After commanding, both rail handlers **write the width into `gdsj.txt`**.

This project reads `gdsj.txt` as the vacuum sensor threshold. The whole file is two lines:

```text
156
False
```

One number. Two quantities now claim it:

| reading | evidence |
|---|---|
| seated-vacuum ADC threshold | the reverse-engineering report |
| PCB rail width, mm | the vendor's own decompiled write path |

And **156 is an ordinary board width in millimetres**, comfortably above the vendor's own
60 mm floor. Meanwhile the trip value of 150 that this project pairs with 156 is **not in the
file at all** — `smt_migration::vacuum` has said so since it was written.

⚠ So one reading rests on a report and the other on the vendor's binary, and they claim the
same line. `smt_migration::vacuum` is **not** changed on the strength of that: a plausible
second reading is not a refutation of the first, and swapping one unproven meaning for
another is the same mistake facing the other way. What changed is that `gdsj.txt:line1` is
now a **blocking** `MigrationGap`, so no profile freezes and no vacuum interlock arms on a
number whose *source* is disputed.

⚠ The type is still `VacuumConfig` and the field still `seated_threshold_adc`. Renaming them
to something neutral would hide the dispute behind tidy vocabulary — the name states a claim,
and the claim is what is in question.

**One line of IL settles it**: which line of `gdsj.txt` `p032oDU5VJ` / `MFt2KAKgkA` write to,
and where the vendor reads its vacuum threshold from.


### 10.30 Bank B is the blow-off — proved, not fitted (2026-09-13)

§10.29 called `0013`…`0024` a "second per-nozzle output", said a release puff *fit*, and
refused to write it down as known. It is known now, and the evidence is the whole family.

#### The pattern — identical in all 108 frames, and it is only **half** the cycle

⚠ **Read on 2026-09-13: this is the *place* half.** Every site scanned closes the vacuum and
then puffs. The **pick** half — which must open a vacuum somewhere, and under §10.33 that
means `00<n>k` — is elsewhere in `TanlDPq44` and has **not** been read. So "identical in all
108 frames" is true of the frames found, and the frames found are one side of the operation.

That does not weaken the valve map or the polarity, both of which rest on other evidence. It
does mean anything reproducing the full pick-and-place cycle is missing a half, and this
document should not be read as if it held one.

```text
00<n>q                          nozzle n's vacuum valve          (bank A)
sleep(PFE7MJ6ErV[...])
if (FqBuF0dWFt.Checked)         checkBox吹气 — the blow checkbox
    00<n+12>k
    sleep(kMluui6Jrs)           textBox吹气 — the blow TIME
    00<n+12>q
then the same nozzle's Z move   (textBoxZ, c2mR6Pn7xM, V3LshEnSL2)
```

| count | |
|---|---|
| 108 bank-B frames | 54 `k`/`q` pairs, exactly balanced |
| 54 of 54 | behind `FqBuF0dWFt`, the blow checkbox |
| 54 of 54 | using `kMluui6Jrs`, the blow-time box, as the gap |
| 98 of 108 | immediately after the same nozzle's bank-A frame |

Every pair sits behind the blow checkbox and takes its gap from the blow-time box. That is
not a numeric coincidence to be read carefully — it is the mechanism.

```text
00<n>k / 00<n>q    n = 1…12      nozzle n's vacuum valve
00<n>k / 00<n>q    n = 13…24     nozzle n − 12's blow valve
```

⚠ **The annotation on the first line of that listing said "vacuum, nozzle n" against a `q`**,
written before §10.33 established which letter opens. Read with §10.33 the whole block is a
**place**, not a pick, and it reads cleanly:

```text
00<n>q        close nozzle n's vacuum        — release the part
wait
00<n+12>k     open the blow      \
wait the blow time                > a puff to push it off the nozzle
00<n+12>q     close the blow     /
then lift Z away
```

⚠ That is one of the five independent behaviours supporting `k` = open — §10.33 holds the
authoritative list — and it is the strongest of them, because the alternative reading makes
this sequence incoherent:
*open* the vacuum, then *close* the blow, wait, *open* the blow and leave it open — while
lifting the nozzle away from a part it has just gripped.

The listing's datagrams were right; only the word beside one of them was. Corrected rather
than rewritten, because the site itself is evidence.

And it explains the thing §10.29 could only note: **no button sends bank B** because
`开真空` controls the vacuum only. The blow is an *option* that acts during placement and
only when ticked.

#### ⚠ A correction to this project's model of the purge

This document has treated the purge as a separate subsystem — `1022r` / `10<t>Q` / `1032r`
on the head board (§10.11). Those are the **enable and the timing**. The air itself moves on
the per-nozzle `00<n+12>` family, and nothing here knew the two were connected.

That has a consequence worth more than the naming:

> `10<t>Q` sends the blow time **to the board**, and `kMluui6Jrs` — the same textbox — is
> used **again** host-side as the `Thread.Sleep` between the two frames of every pulse.

One number, two roles: pulse length on the controller, wait on the host. ⚠ An implementation
that sends `10<t>Q` and then uses its own gap, or that paces correctly and never sends
`10<t>Q`, drifts out of step with the board by exactly the difference. The coupling is
invisible from either call site, so it is documented at both.

#### ⚠ What is still open: the polarity, on a live actuator

The order is `k` **then** `q`. Under the `q` = on convention — grounded for the pump by
`10188q` sitting beside the vendor's `真空泵打开` — that reads as off, wait, on, and *left*
on. Backwards for a puff.

Either this family's polarity is inverted relative to the pump, or `k` fires the pulse and
`q` returns the valve to its rest state. **The IL cannot separate those.**

So `blow_pulse_sequence` emits the vendor's pair verbatim and takes no `on`/`off` argument.
Reproducing the observed frames is correct whichever way the polarity runs; choosing a
direction for an air valve on a nozzle above a board is not. `encode_head_valve` still takes
`on`, and its documentation now says plainly that `on` means *the letter `q`*, grounded for
the vacuum bank and not for this one.

⚠ The residuals behind that caution are unchanged: the E-stop cuts the **motor** power path.
It is single channel, has no external device monitoring, no guard interlock, and it needs a
person's hand — and it is not obvious that it drops air at all.


### 10.31 All 24 inbound tokens, and two of them change safety claims (2026-09-13)

The inbound vocabulary is fully decoded. Two entries land on safety-relevant statements this
project had been making, and one of those statements was false.

#### The alarms — and the first stop that reaches both boards

```text
x+  x-  y+  y-      触发限位                    a limit tripped
jt                  飞达弹起保护，单击解除保护   feeder bounce protection
```

All five run the same handler:

```text
Piq8VH7uXG = ...
clb7o45D8W = ...          the in-flight flag
"106r"  ->  :1000
"106r"  ->  :2000
```

⚠ **`106r` is the first stop known to reach the head board.** Until today the console, its
documentation and `encode_gantry_jog_stop` all said no head-board stop was known and the
E-stop was the only thing that stopped both. That had become false. It is corrected under
the rule in `docs/SAFETY-RESIDUALS.md`, with the entry written there first.

⚠ **What is not claimed.** `106r` is read as a stop from *context* — the handler that sends
it is the one that fires when a limit trips. Nothing was captured and no vendor string names
it. So it is issued **alongside** `101n` / `102n`, never instead, and `encode_soft_stop_all`
attempts every step even after one fails: a stop that gives up halfway because one link is
down is the worst possible behaviour for that button.

#### ⚠ The boards report limits — and the residual does not move

`x+` / `x-` / `y+` / `y-` name which end of which axis, and they come **from a board**. So a
hardware limit layer exists that the host binary alone could not reveal.

That is genuinely reassuring and it changes **nothing** about
`SafetyResidual::NoControllerSideTravelLimit`:

> Reporting is not enforcing. A board that says "I hit the limit" into a socket nobody is
> reading has enforced nothing.

The stop is sent **by the host**, in response. Whether either board also stops itself cannot
be read from the host's binary at any effort. Until that is measured on the machine, the
chain from limit to stop is: board emits → network delivers → host alive → host parses →
host sends `106r` over **two separate links**, either of which can be down independently.
Five links, all software or network, standing where a wired limit input would be one.

⚠ The residual text is unchanged and `SafetyResidual::AS_BUILT` is unchanged.

#### Reset-complete has **two** messages

```text
ok  ->  IL_eb48d  ->  falls through to IL_eba48
p   ->  IL_eba48  directly
```

Both reach the flag-clearing block. ⚠ A reader waiting only for `ok` can wait through a `p`
that already said the machine was done. `Inbound::ResetComplete` now carries which word
arrived — they mean the same thing, and they are kept apart because one was decoded a day
after the other and the next surprise of that kind should be visible in a log.

#### `OK` in capitals is the link handshake

```text
OK  ->  IL_eacb0
        机头通信成功    head communication established
        x2k7KxgQeQ = …  the upper board's liveness flag
        机头失联        head lost
        系统失联        system lost
        连接成功        connected
```

⚠ So the two boards announce themselves with a word that differs from the reset-complete
word **only by case**, on the same socket, on a receiver that never checks the sender.
`parse_inbound` is case-sensitive and there is a test pinning both.

#### The rest

| token | what it does |
|---|---|
| `B` | zeroes the Z positions, renders `"0.00"` — motion end |
| `P` | the same pattern at `IL_ebd6a` |
| `A` `Z` `f` | jump to `IL_117d` → `ret`. **No-ops**, probably vestigial |
| `Ca` `bk` | both to `E3v7xx6Uso` |
| `Cb` | `Q2o7STT3sD` |
| `Cc` | `Q2o7STT3sD`, `xEr78OrSCG` |
| `D` | `oZv7dnRPIq`, `"f2"` |
| `d` | `clb7o45D8W`, `"f2"` ×2, `BDm7rqJb4p` |
| `cf1` | `1号触发` — trigger 1 |
| `k` | the dialog `正在测试元件模板，请先抛料` |
| `by` | `QjLYIfKdvV`, **`p032oDU5VJ`**, `"60"` |
| `bc` | `1033r`, `10186q`, `10187q`, `10185k` — all to `:1000` |

Two of those are worth pulling out.

**`by` calls `p032oDU5VJ`** — the rail-width *open* subroutine, with the 60 mm bound. So a
board can ask the host to widen the rails. ⚠ That is an inbound message that causes outbound
**motion**, which is a shape worth knowing about before writing a receiver that acts on
everything it decodes.

**`bc` sends `10186q`, `10187q`, `10185k`** — the three unnamed gantry outputs from §10.26's
start sequence, here in the *opposite* polarity to how the cycle start sends them
(`10186k`, `10187q`, `10185q`). Still unidentified, but now known to be switched both ways
by two different triggers.

#### ⚠ One token unaccounted for

`KK` was in the original 36-token list and is **not** in the dispatch table — it is never
compared against `ldarg.1`. So it came into that list from somewhere else, and where is not
established. It is carried as an undecoded word.


### 10.32 The six ambiguous fields, and five tokens the software throws away (2026-09-13)

§10.31 left six fields whose *effect* was visible and whose *meaning* was not. All six are
closed, and none of them needs the vendor.

#### Four named by the message they guard

| field | the message it gates |
|---|---|
| `Piq8VH7uXG` | `限位报警，请先复位解除报警` — limit alarm; reset first to clear it |
| `sqdvZILPGN` | the upper camera LED's cached state (`关闭上相机LED` ×22, `打开上相机LED` ×11) |
| `Q2o7STT3sD` | `未检测到PCB板，请先进板` — no PCB detected; load a board first |
| `BDm7rqJb4p` | `正在执行命令，请停止后再执行此操作` — a second in-flight flag, set by token `d` |

⚠ `Piq8VH7uXG` is **the most-read guard in the whole program**: 54 read sites across 50
methods, written only by `TanlDPq44`. It is what `x+` / `x-` / `y+` / `y-` set. So a limit hit
on this machine does not merely stop the current move — it **latches**, and the vendor's own
words say the machine must be reset to clear it.

#### Two that had no message because they are not that kind of field

**`xEr78OrSCG`** is read 29 times, only inside `TanlDPq44`, always as
`ldfld ; ldc.i4.1 ; bne.un` — a plain `if (x == 1)`. And it is written immediately beside
`Q2o7STT3sD` in every site examined:

```text
stfld Q2o7STT3sD
ldc.i4.0
stfld xEr78OrSCG
```

A pair: `Q2o7STT3sD` is *a board is present*, `xEr78OrSCG` is *how far through that board we
are*. `HaRbhix5G` (the clamp cylinder) and `Sq9mP5JFf` (board out) both zero it — the stage
resets when the board leaves or the clamp opens.

**`E3v7xx6Uso`** is dead code. Three references in the entire binary: the declaration, one
write of `1`, and **no reads**. Tokens `Ca` and `bk` both dispatch there, set it, and nobody
ever looks.

#### ⚠ Five of thirty-five inbound tokens have no effect at all

`Ca` and `bk` set a field nothing reads. `A`, `Z` and `f` jump to `IL_117d` → `ret`.

The boards send them — they would not have `case` labels otherwise — and the vendor's
software discards them. **So the board's protocol is larger than the software that drives
it.** For `MachineLink` that means these need no handler; it also means the vendor's binary
is a *lower bound* on what these controllers can say, not a specification of it. Every
"undecoded" conclusion in this document inherits that caveat.

#### What this closes on the vendor list

Of the six fields: four were named by their own message, one is a state pair with a field
already understood, and one is dead. **None needs asking.** What is left for the vendor is
the `k`/`q` polarity in the valve family — and even that yields to a passive capture, or to
watching a nozzle while somebody presses `开真空`.

#### ⚠ And a note on the limit layer, stated once more because it keeps drifting

A latching alarm that demands a reset is characteristic of something serious, and it is
tempting to read it as evidence that the board protects itself. It is not. `Piq8VH7uXG` is a
**host-side field**; the latch, the refusal and the `106r` all live in the vendor's `Form1`.
What the board does is emit four characters.

`smt_contract::fault::FaultCode::UnexpectedLimitSwitch` was given `ManualReset` latching,
`WholeMachine` isolation and an `ImmediateStop` response long before any of this was read,
and the machine agrees on all three. ⚠ It diverges on the fourth deliberately: the vendor
lets any operator clear the alarm with `复位`, and this project requires
`ResetAuthority::Maintenance`. An axis that reached a hardware limit did so because a number,
a fixture or a mechanism was wrong, and a button that makes the message go away is not a
diagnosis.


### 10.30a Correction — the vision path's control flow was read backwards (2026-09-13)

§10.28 described the vision-homing path and got its structure inverted. The correction is
filed here rather than by editing that section into shape, because the *shape of the mistake*
is worth more than a clean page.

#### What it actually is

```text
IL_ebbe4…  zero the Y offsets (jFE759914t, c6rsEibiiP, p0WsH8s5D3, kJ08B4CGaQ)

.try {
    IL_ebc18   l7QsS8Rxry = …
    IL_ebc35   "101r"
    IL_ebc3a   ->  T1hrhOJVB  (:1000)
    IL_ebc3f   leave IL_ec382          success: leaves, clearing nothing
}
catch (Object) {
    IL_ebc46   if (tdEsqv6PlT != 0) goto IL_ebd49
    IL_ebc52   clb7o45D8W = 0
               LnT8tRhMfC = true
               u7f77mEoFH  = 0
               pZmnn3wIw8  = 0
               … and dozens more fields zeroed
    IL_ebd49   "视觉寻零复位失败，请检查曝光值或者重新建立原点模型"
    IL_ebd5f   MessageBox
    IL_ebd65   leave IL_ec382
}
```

`IL_ec382` is a bare `ret` — the last instruction of `TanlDPq44`, jumped to from 220 places.

#### The mistake, named

§10.28 read `IL_ebc4b` as a `brtrue` on "did the vision search succeed?", concluded the clear
sat on the success branch, and therefore that a **failed** search strands the flags forever.

Every step of that is wrong:

- `IL_ebc4b` is the head of a **`catch`**, not a branch in straight-line code.
- Its condition is `tdEsqv6PlT`, not the vision result.
- `IL_ebd5a` is not a branch target — it is the handler body, reached by falling *through*
  the clearing code.

So the catch is **sane error handling**: on an exception it returns the machine to idle and
tells the operator. The opposite of the defect that was written down.

⚠ The lesson is about method, not about this handler. Exception flow does not read like
branch flow, and `brtrue` near a `leave` is exactly where that difference hides. §10.28 was
written from a jump table without establishing the `.try` boundaries first, and produced a
confident, specific, plausible account of a bug that is not there. **It was also the most
satisfying answer on offer at the time** — which is the part worth remembering.

#### What survives, and it is the half that mattered

- `OLtNK6Gbbf` is `checkBox使用图像为零点`, vision-assisted homing, and its state persists.
- ⚠ **The vision path sends `101r` to `:1000` after the board's `ok`.** That is a datagram
  our `vendor_reset_sequence` does not send, and it remains the leading explanation for the
  owner's 2026-09-12 report that the gantry "used to stop at the beginning" and no longer
  does.

Nothing about the correction touches that, because it never depended on which branch cleared
what.

#### The new question the correction opens

On the **success** path, `leave` goes straight to `ret` and nothing is cleared. So what
clears the flags when the path completes normally? Three candidates:

1. `ok` arrives again and the checkbox routes differently the second time.
2. Another message (`p`, `z1`…`z12`) does it.
3. The flags are **deliberately** left set until the `101r` motion finishes.

⚠ The third fits the rest of the design and is not established. `101r` starts a movement, so
"a command is in flight" staying set until the board reports completion is exactly what that
flag is for.

#### What it does to the live hypotheses

Three become two, and both have one root:

| was | now |
|---|---|
| the parameters are not resent | ⚠ **not dead — see §10.37**; this row was written on an incomplete check |
| `ok` never arrives | stands |
| the vision path strands the flags | reshaped: *if* vision succeeds, the flags stay set until a completion message that may never come |

Both survivors say the same thing: **the board does not report completion.** One passive
listener on 6666 tests both at once, sends nothing, and also yields the `101w` → `ok`
latency that §10.27 established cannot be recovered from the binary at any effort.

⚠ And the standing caveat from §10.28 applies to all of it unchanged: these flags live in the
vendor's `Form1`, the Windows host was wiped on 2026-09-12, and that software is not running
on this machine. What transfers is the missing `101r` and the question of whether the board
speaks at all — both facts about the wire.


### 10.30b There is no vision call in the block that sends `101r` (2026-09-13)

Re-reading the `.try` corrected in §10.30a turned up something neither section noticed: it
contains **no Halcon call at all**. Two instructions of substance —

```text
IL_ebc18   l7QsS8Rxry = …
IL_ebc35   "101r"  ->  :1000
```

— and a `leave`. So whatever the vision origin search *is*, it does not happen here. Either
the board does it on receiving `101r`, or it happens earlier in the case body before
`IL_ebb5d`, which has not been read.

#### ⚠ What this costs the leading hypothesis, and what it leaves

§10.28 and §10.30a both described `101r` as the datagram that "runs a vision search for the
taught origin", and `smt_link::udp::vendor_reset_sequence` said so in its own documentation.
**None of that was ever supported.** `101r`'s meaning has been marked *inferred* since
§10.26 — read from its position as the last act of the start sequence — and the vision
reading was layered on top of an inference without anything new underneath it.

Trimmed everywhere it appeared. What remains is smaller and is still the live lead:

> With `使用图像为零点` ticked, the vendor sends a datagram after the board's `ok` that
> `vendor_reset_sequence` does not send.

That is enough to explain "it used to stop at the beginning and now does not" without
claiming to know what the datagram does — and the claim it *drops* is the one that would have
sent somebody looking at camera exposure for a fault that may be nothing to do with a camera.

⚠ Worth stating as a pattern, because this is the second time in two sections: each layer
here was individually plausible, and the stack of them produced a specific mechanism nobody
had evidence for. `101r` = start (inferred) → runs vision (assumed) → therefore the missing
stop is a vision stop (concluded). Only the first link had a source.

#### What that leaves as the one surviving hypothesis

| | |
|---|---|
| the parameters are not resent | ⚠ **not dead — see §10.37**; the vendor sends none at *startup* but pushes them all on `ok` |
| the vision path strands the flags | **dead** — §10.30a, the `catch` restores state correctly |
| **the completion message never arrives** | **standing** |

And the open question that feeds straight into it: on the non-exception path the `.try`
leaves without clearing `clb7o45D8W`, so **which inbound message clears it?** If none does,
the normal path reaches the same deadlock as the failure path was wrongly accused of. That is
answerable from the IL, and it is the next thing worth reading.


### 10.30c The loop closes, and one hypothesis is left without a rival (2026-09-13)

§10.30b ended on a question: on the non-exception path the `.try` leaves without clearing
`clb7o45D8W`, so what clears it? Answered by attributing all 31 of its zeroings inside
`TanlDPq44` to the case they sit in.

```text
<main body>      22    the placement cycle itself, not an inbound case
p                 3
x+ x- y+ y-       1 each    the limit alarms
d                 1
jt                1         feeder bounce protection
```

⚠ **`ok` is not in that list, and its absence is the finding rather than a gap.** `ok`
dispatches to `IL_eb48d`, which sits immediately *before* `IL_eba48` — the `p` case — and
falls through into it. So the clearing code is counted under `p` because that is where it
lives, and both messages reach it.

```text
IL_eb48d   'ok'
IL_eba48   'p'      <- ok falls through to here
IL_ebd6a   'P'
IL_ebf2d   'B'
```

`p` is the direct entry to a block `ok` arrives at the long way. The board may send either
and the result is identical.

#### So the vision-success path is not a dead end either

```text
try { "101r" -> :1000 ; leave }      flags stay set, deliberately
   ... the board moves ...
board -> "ok" or "p" on 6666
   -> IL_eba48 -> clb7o45D8W = 0
```

§10.30b guessed that the flags were "meant to stay set until the board reports the motion
finished". That guess is now confirmed, and by the ordinary mechanism rather than a special
one: the vision path waits for exactly the message the direct path waits for.

#### All three reset paths converge

| path | how it clears |
|---|---|
| direct | `ok` / `p` → the shared block |
| vision, succeeded | `ok` / `p` → the same block |
| vision, failed | the `catch` → clears, then the dialog |

**None of them has an independent way to hang.** The only state in which this machine stays
"a command is in flight" is: no `ok`, no `p`, and no exception — the board silent.

#### One hypothesis, no rival

| | |
|---|---|
| the parameters are not resent | ⚠ **not dead — see §10.37**; startup sends none, but `ok` pushes the whole `:1000` set |
| the vision path strands the flags | dead — §10.30a, the `catch` restores state correctly |
| **the board does not report completion** | **standing, and now uncontested** |

⚠ "Uncontested" is not "proved". It is the last hypothesis *this analysis* generated, and the
analysis has produced two confident wrong mechanisms in two days. What makes it different is
that it is a claim about **the wire** — testable by listening, with nothing sent.

#### The test, restated for the machine that exists

The obvious-sounding test is "press `复位` in the vendor software and watch 6666". ⚠ **That
software is not installed** — the Windows host was wiped on 2026-09-12 — and the instruction
keeps reappearing because it is the natural way to say it. It is written here once, plainly,
so that nobody sets off to follow it: the test does not need that software.

> In this project's console: press **Clear** on the signal log, command the reset, and watch
> the **Reset complete** line. It decodes `ok` and `p` alike (`Inbound::ResetComplete`) and
> shows which word arrived.

- A word appears → the board reports completion, the protocol is sound, and the fault is in
  `MachineLink` or above.
- Nothing appears → the board does not report completion. Root cause found, and it is not in
  any host software.

Either way the same run yields the `101w` → completion **latency**, which §10.27 established
cannot be recovered from the binary at any effort — there is no timeout anywhere in the
vendor's reset path, so it waits forever and never had to know the number.

⚠ And a detail the test should not trip on: 22 of the 31 clearings are in the placement
cycle's main body, not in any inbound case. The flag is mostly managed by the cycle itself;
the inbound messages are how it gets released when **no** cycle is running, which is exactly
the situation after a reset.


### 10.33 The valve polarity: strong evidence, and the one thing that fights it (2026-09-13)

The `开真空` button is a toggle with two branches, and its caption is the lever:

```text
branch 1:  b2s8yt6mE0 = 1
           Tf1h7afSud.Text = "关闭真空"      the button now offers to CLOSE
           10188k  ->  :1000
           001k … 0012k  ->  :2000

branch 2:  b2s8yt6mE0 = 0
           Tf1h7afSud.Text = "打开真空"      the button now offers to OPEN
           10188q  ->  :1000
           001q … 0012q  ->  :2000
```

#### Five behaviours say `k` is the **open** letter

⚠ **This list is the authoritative one.** The evidence arrived over a day across §10.30,
§10.33 and §10.35, and those sections each said "three", "a fourth" and "a fifth" as they
were written. Anywhere a count appears elsewhere, it is that section's snapshot; this is the
tally.

| # | behaviour | why the other reading fails |
|---|---|---|
| 1 | the blow pulse is `00<n+12>k` → wait → `00<n+12>q` | reversed it is close, wait, open, and *stays* open — not a puff |
| 2 | `复位` and `XY轴回零` both send `001q`…`0012q` before homing | reversed, twelve nozzles hold vacuum while the machine homes |
| 3 | the `开真空` toggle's `k` branch then offers to **close** the vacuum | on the usual WinForms idiom it has just opened it |
| 4 | the place block is close-vacuum → puff → lift (§10.30) | reversed, the nozzle opens its vacuum and leaves the blow on while lifting off the part |
| 5 | the **pick** opens with `00<n>k` (§10.35) | a pick beginning with `q` would have ended the reading outright |

Each is independent of the others. Number 5 is the one that could most cleanly have killed
the reading, and number 4 is the strongest positively — a whole operation making sense rather
than a single frame.

A supporting count, from a separate scan: **49 of 49 blow pulses follow a `00<n>q` on the
same nozzle**, without exception. ⚠ Under the losing reading the machine would be blowing air
while still drawing suction on the same nozzle. (Different filter from the 54-pair and
108-frame figures above — those are not arithmetic on one another, and writing them as if
they were would invent a precision nobody measured.)

#### ⚠ The one thing that fought it was my own misreading — see §10.36

This section originally ended here with a conflict: `真空泵打开` ("vacuum pump on") pairs with
`10188q` at twenty sites, while the branch that appears to *open* the valves sends `10188k`
beside them. It floated an exhaust-valve theory to reconcile them and correctly refused to
lean on it.

**There was never a conflict.** `真空泵打开` is not a datagram description — it goes to
`set_Text` on a toggle button and never reaches the wire (§10.36). Read as a caption it says
the *next* action, so it marks the pump as currently **off**, and `10188q` is the pump's off
letter. Pump and valves agree.

The exhaust-valve theory was unnecessary, and the instinct not to lean on it was right for
the wrong reason: it was not a risky rescue of a good reading, it was a rescue of a conflict
that did not exist.

#### Where that leaves it

Strong, circumstantial, and not settled. Three behaviours against one string pairing is a
good bet, and a good bet is not what this project puts behind an air valve on a nozzle above
a board.

So the ambiguity was taken **out of the API** instead of resolved in it:

- `encode_head_valve` took `on: bool`, mapping `on` → `q`. That parameter asserted the
  *losing* reading, and a caller could not have known.
- It now takes [`ValveSignal::K`] / [`ValveSignal::Q`] — **named after the letter on the
  wire**. An enum spelled like the protocol cannot be wrong about the protocol's meaning.
- `blow_pulse_sequence` is unchanged and remains the way to blow: it reproduces the vendor's
  own pair and never needed the answer.

⚠ The `⚠` on the old `bool` said the blow bank's polarity was unknown. It did not say the
*vacuum* bank's was, because at the time `10188q` looked like it settled that. Half a warning
is how a reader ends up confident about the wrong half.

#### The test, and it is cheap

Arm the console, send `001k`, and watch nozzle 1 — a finger near it is enough. Then send
`001q`. One of the two pulls. ⚠ Pump state matters: if nothing happens on either, send
`10188q` first and repeat. Nothing here moves an axis.

That single observation settles the polarity, and with it the identity of `10188`.


### 10.34 `KK` is a start command, not a status word (2026-09-13)

§10.31 left `KK` as the one token from the original 36-word list that was not in the dispatch
table, and recorded that where it came from was unestablished. It was never in the table
because it is not checked the same way: `brfalse <skip>` rather than `brtrue <target>`, with
its body **inline at `IL_04f6`** — immediately after the telemetry parse and before the main
dispatch chain.

Its body is 419 instructions, the largest inbound case in the program.

```text
Q2o7STT3sD = …                      PCB present
if (checkbox) …
"10182q"  ->  :1000   sleep         clamp cylinder
"1032r"   ->  :1000   sleep         blow disable
"1042r"   ->  :1000   sleep         ⚠ NEW — seen on no other outbound path
"10182k"  ->  :1000   sleep         clamp
clb7o45D8W = …

未收到启动命令，当前操作无效          refused unless already primed
tdEsqv6PlT = …                      the telemetry display gate

load "mark.shm"                     打开Mark点模板失败，请先导出Mark点模板!
load "xz.tup"                       打开飞行标定数据失败，请检查!

button -> "暂停贴片"  ("pause placement"), made visible
"10186k"  ->  :1000   sleep
"10187q"  ->  :1000   sleep
"10185q"  ->  :1000
```

That is `rGmQGKm0Z` — the `手动启动` button of §10.26 — frame for frame: the same three
unnamed outputs, the same two file loads, the same caption change.

#### ⚠ What it means, and it is the most consequential thing in this protocol

**`KK` is the inbound equivalent of the start button.** A board can ask the host to begin a
placement cycle — from a physical start button on the machine, or a transfer-table signal.

Three consequences:

1. **Inbound is not only reporting.** Everything else decoded so far tells the host what
   happened. This one tells it what to *do*. A receiver written on the assumption that
   inbound is passive is wrong about one message in thirty-six, and it is this one.
2. **`1042r` is new** — it appears on no other outbound path found so far, and is
   unidentified.
3. **The count is 36, not 35.** `KK` is the thirty-sixth, hiding behind a different check
   pattern.

⚠ **Nothing in this project acts on it, and the invariant is now a test rather than a
property of the current layout** (`docs/SAFETY-RESIDUALS.md`, 2026-09-13). `Inbound::
StartRequested` exists so the message is *visible*: the console shows **START REQUESTED by
the board (KK) — NOT acted on** in the alarm colour. A board that can ask the host to start is
harmless only as long as nothing answers.

⚠ And this is the fifth vendor path where something other than an operator's decision reaches
an actuator, after §10.11's purge-at-startup and the three handlers of §10.25 and §10.26 that
call `rM4IMQyT54` themselves. Four accidents would be bad luck; five is how that software is
built.

#### Safe to watch for

Seeing `KK` during the passive listening test is **safe with this console**, which sends
nothing in response. It would not be safe with the vendor's software running and primed — and
that software is not installed here, which for once is the reassuring half of that fact.


### 10.35 The pick half — and the polarity is as settled as the IL can make it (2026-09-13)

§10.30 recorded the *place* half and §10.34's follow-up admitted the pick half had never been
read. It has now, and the two are symmetric.

```text
pick                                     place
────────────────────────────────────     ────────────────────────────────────
00<n>k        vacuum OPEN                00<n>q        vacuum CLOSED
Sleep(yKK7qJYNjd[n])                     Sleep(PFE7MJ6ErV[n])
                                         if (checkBox吹气) {
                                             00<n+12>k     blow open
                                             Sleep(kMluui6Jrs)
                                             00<n+12>q     blow closed
                                         }
Z move                                   Z move
```

⚠ Unlike the place sites, which are per-nozzle and spread out, the twelve pick frames go out
**together as a burst**.

#### The fifth piece of evidence, from a site none of the others touched

The pick opens with **`00<n>k`** — the fifth of the five behaviours §10.33 now tallies, and
the one that could most cleanly have killed the reading. A pick that began with `00<n>q`
would have ended it.

Five independent behaviours, and — after §10.36 — **nothing at all on the other side**. That
is as far as the IL can take it, and it is further than expected: the lone counter-example
turned out to be a misread caption.

⚠ **The API is not changing on the strength of it.** `encode_head_valve` keeps
[`ValveSignal::K`] / [`ValveSignal::Q`], named after the letter — not as a hedge, but because
naming a wire field after the wire is the right design whatever the answer turns out to be.
What is left is not a coin-flip to insure against; it is the identity of `10188`, and one
observation at the machine settles it: send `001k`, watch nozzle 1, then `001q`.

#### ⚠ The two "delay arrays" are always zero — and I said they were tuned calibration

```text
int32[] yKK7qJYNjd      new int[12], indexed by nozzle, after the pick's 00<n>k
int32[] PFE7MJ6ErV      new int[12], indexed by nozzle, after the place's 00<n>q
```

Eleven locals feed those 132 stores — `V_26`, `V_35`, `V_61`, `V_100`, `V_108`, `V_126`,
`V_135`, `V_142`, `V_203`, `V_211`, `V_217` — twelve slots each. **Every one of the eleven
has exactly one store, and that store is `ldc.i4.0`.** No other value ever reaches them.

So both are all zeros, at all 132 sites, and:

```text
Sleep(yKK7qJYNjd[n])   ==   Thread.Sleep(0)
Sleep(PFE7MJ6ErV[n])   ==   Thread.Sleep(0)
```

`Thread.Sleep(0)` in .NET yields the rest of the thread's quantum. It is a **yield, not a
wait**.

⚠ **The first version of this section called them "tuned calibration nobody knew existed" and
invoked `CLAUDE.md`'s rule about preserving tuned calibration.** They are an array of zeros.
The per-nozzle *structure* is real; the content is not, and the structure was read as
evidence of the content. That is the same over-reading as §10.28 and §10.30b, made one
section after warning about it — and the tell was the same each time: a specific, dramatic
claim resting on shape alone.

#### The corrected cycle timing: **two** tunable delays, not four

| delay | reality |
|---|---|
| `kMluui6Jrs` | 吹气 blow time — line 18 column 5 ✅ **real** |
| `间隔时间` | the feeder row's own interval column ✅ **real** |
| `yKK7qJYNjd[n]` | **always 0** — a yield |
| `PFE7MJ6ErV[n]` | **always 0** — a yield |

⚠ **The `fzku.txt` lead is dead, not pending.** The previous version of this section proposed
that the arrays were fed from `取料延时` / `放料延时` (columns 7 and 8, which
`smt_migration::package` already migrates as 200 ms and 100 ms). Finding the writer was
supposed to settle it. It did: the writer stores zero. Those columns are read into the
vendor's UI and **do not reach this cycle**, so whatever they are for, it is not this.

#### What is actually true about the cycle's timing, and it is worth having

**The vendor puts no delay at all between opening a nozzle's vacuum and moving Z**, and none
between closing it and moving away. The only real pauses in a pick-place are the blow time
and the feeder interval.

⚠ That is a fact worth knowing before reproducing the cycle: a reimplementation that adds a
settle delay there is *diverging from the machine's proven behaviour*, which may well be
right — a vacuum needs time to seat — but is a decision to take deliberately rather than
inherit. Either the board manages the settle itself, or the vendor never needed one.

Two readings of why the arrays exist at all, and the IL cannot separate them: a design that
was meant to be per-nozzle tunable and never was, or a deliberate `Sleep(0)` yield letting
the UI thread breathe between a UDP send and the next move. The naming and the paired
per-nozzle arrays fit the first.


### 10.36 `真空泵打开` is a button caption, and that was the whole conflict (2026-09-13)

§10.33 weighed five behaviours saying `k` opens a valve against one string pairing saying the
opposite, and floated an exhaust-valve theory to reconcile them. The theory was unnecessary
and the conflict was mine.

#### The strings never reach the wire

All thirteen sites go to `set_Text` on one control:

```text
Lhuhxvf43k.Text = "真空泵打开"   /   "真空泵关闭"
```

They are the caption of a **toggle button**. This document read them as descriptions of the
datagram beside them, which is where the inversion came from.

#### And a caption on these buttons names the *next* action, not the current state

Proved, not assumed — the `开真空` button carries a state flag alongside its caption:

```text
b2s8yt6mE0: 0 -> 1     caption <- "关闭真空"  ("close the vacuum")     sends k
b2s8yt6mE0: 1 -> 0     caption <- "打开真空"  ("open the vacuum")      sends q
```

The flag says what the state became; the caption says the opposite. So the caption offers the
next action. Applying that to the pump:

| caption set | meaning | sent |
|---|---|---|
| `真空泵打开` — "open the pump" | the pump is now **off** | `10188q` |
| `真空泵关闭` — "close the pump" | the pump is now **on** | `10188k` |

#### So the polarity is uniform where it matters

```text
10188   vacuum pump        k = on,    q = off
00<n>   the 24 valves      k = open,  q = closed
```

The `开真空` button sending `10188k` **and** `001k`…`0012k` together is not an anomaly needing
an exhaust valve to explain — it is the pump and the valves being switched on together, which
is what that button is for.

#### The LEDs really are the other way, and that pairing is sound

```text
10190 / 1025   camera LEDs   q = on, k = off
```

⚠ Here `打开下相机LED` / `关闭下相机LED` sit **directly beside the datagram** as descriptions
of the action, not as `set_Text` on a control. That pairing is evidence and stands.

#### Two conventions, with the boundary in a different place than recorded

Not "the valve family versus everything else" — that was this document's reading. It is:

| | |
|---|---|
| **pneumatics** — pump and valves | `k` = active |
| **lighting** — the camera LEDs | `q` = on |

Two physical subsystems, most likely two pieces of hardware on the board. That boundary makes
more sense than the one it replaces, which cut through the middle of the pneumatics.

#### ⚠ The lesson, which is not the same as the last three

§10.28, §10.30b and §10.35 were over-readings: a claim built on shape alone. This one is
different and worth separating. It was a **category error** — a string in a binary is not
self-describing, and `ldstr "真空泵打开"` tells you nothing about what happens next until you
follow where it goes. Thirteen sites, all to `set_Text`, and the check was one grep.

It is also the reason five behaviours were held at arm's length for a day: the conflict they
were being weighed against was never real.

#### What this does and does not settle

`ValveSignal::K` / `ValveSignal::Q` keep their letter names — naming a wire field after the
wire is right regardless — and semantic aliases are added now that the IL is unambiguous.

⚠ **Still never observed on the machine.** Everything above is the vendor's host code. The
one observation stands and now has a prediction attached: send `001k`, and nozzle 1 should
pull. If it does not, six behaviours and a caption convention are all wrong together, which
would be worth knowing immediately.


### 10.37 `ok` pushes the whole gantry parameter set — and revives the hypothesis I killed (2026-09-13)

§10.20 declared "the boards forget their parameters and nobody re-sent them" **wrong**, on
this evidence:

| method | datagrams to `:1000` | to `:2000` |
|---|---|---|
| `Form1::.ctor` | 0 | 0 |
| `Form1_Load` | 0 | 0 |

Both figures are right. The conclusion is not. **The parameters are not sent at startup; they
are sent in response to `ok`.** The `ok` case body is 511 instructions and it does this:

```text
"主控通信成功"      ->  set_Text  (a caption — not sent; cf. §10.36)
"10666r"                       ->  :1000   sleep      ⚠ new, unidentified
"51" + Xtzw × QsDsumaT9L + "S" ->  :1000
"52" + Ytzw × C98sruTIGY + "S" ->  :1000   sleep
"61…S"  "62…S"                 ->  :1000   sleep
"71…S"  "72…S"  "73…S"  "74…S" ->  :1000   sleep
"81…S"  "82…S"                 ->  :1000   sleep
"91…S"  "92…S"                 ->  :1000   sleep
"10187k"                       ->  :1000
SUv2CGN9bN()                              the flight-camera parameter upload
"xy网络故障!!!"                            MessageBox on failure
```

Real values — the same `Xtzw × QsDsumaT9L` expressions `D67xwAHpP` uses.

#### The actual flow

```text
1. the program starts and sends nothing
2. the board connects / sends "ok"
3. the program pushes the entire :1000 parameter set
```

So the **lower board does not need to persist anything** — it is refreshed at every
handshake.

#### ⚠ This is most likely the answer to the machine's behaviour

If this project's software stands where the vendor's did and **does not make that push on
`ok`**, the gantry runs on whatever it last held, or on nothing. The set includes
`51…S` / `52…S` — the **initial stop position** — and `91…S` / `92…S`, the homing speeds.

> A machine that homes and does not know where to stop.

That is the owner's original report, described on 2026-09-12, and §10.20 dismissed it with an
incomplete check.

#### ⚠ Coverage: this is `:1000` only

There is **no `p` frame anywhere in the `ok` body** — no `50…p`, no `51`/`52`/`53…p`, no
`61`/`62…p`. The head board's parameters travel only via the `保存设置` button.

So the two boards differ, and it matters:

| board | parameters |
|---|---|
| `:1000` gantry (`xy`) | refreshed on every `ok` handshake |
| `:2000` head (`za`) | ⚠ must genuinely persist — nothing else ever sends them |

#### ⚠ And the vision search is absent here too

511 instructions, no Halcon call. Together with §10.30b that is two separate blocks in the
`ok` path with no vision code in either. Either `视觉寻零` runs entirely on the board, or the
name is misleading and that `catch` simply guards the parameter push. The second reading now
has something going for it: a `catch` around a burst of network sends, reporting
`xy网络故障!!!`, is an ordinary thing to write.

#### ⚠ The error in §10.20, named

Not an over-reading this time and not a category error. **An incomplete search reported as a
complete one.** Two methods were checked, a third was never looked for, and the word
"decisive" was written anyway. The fix is not to check harder; it is to say *which* methods
were examined when claiming a negative — §10.20's own table does say, which is the only
reason the gap was findable at all.

§10.20 is left standing with a warning at its head rather than rewritten, because a disproof
that was itself disproved is worth more intact than tidy.


### 10.38 `ok` is the gantry's link-up, not a completed reset (2026-09-13)

§10.37 found that the `ok` case body pushes the whole `:1000` parameter set. Its **first**
string explains why, and corrects §10.27's name for the message:

```text
ok  ->  XLq7g44Fyy = 1     主控通信成功   the LOWER board (下主板 / xy) is alive
OK  ->  x2k7KxgQeQ = 1     机头通信成功   the UPPER board (上主板 / za) is alive
```

Two link-up handshakes, one per board, and those two flags are what nearly every vendor
button guards on (`设备已断开`, `请打开网络！`).

That completes the logic of the parameter push: **the `:1000` parameters go out when the
board that owns them announces itself** — before any homing, unprompted, at connect.

#### ⚠ What this changes in the code, and it was a live bug

`Inbound::ResetComplete` accepted `ok` and `p` alike, and the console's **Reset complete**
line lit on either. Since `ok` arrives the moment the gantry connects, that line would have
reported a **successful reset at link-up — a reset that never ran**, and the owner's one
decisive test would have returned a false pass.

```text
ok  ->  Inbound::LinkEstablished { board: Gantry }
OK  ->  Inbound::LinkEstablished { board: Head }
p   ->  Inbound::ResetComplete
```

The console now shows a **Link** line (which boards have announced themselves, and when) and
a **Reset complete (`p`)** line, separately.

#### Why §10.27 read it that way, and what it got right

`ok` dispatches to `IL_eb48d`, immediately before `IL_eba48`, and falls through into the
clearing block. §10.27 traced that correctly — the finding was real. The error was inferring
the message's *meaning* from the block it reaches. A link-up clearing the in-flight flags is
perfectly sensible: a board that has just announced itself has nothing in flight.

⚠ Third correction in this line of work, and they are three different failure modes:

| section | what went wrong |
|---|---|
| §10.20 | an **incomplete search** reported as complete ("the board persists them") |
| §10.28 | a **misread control flow** (`catch` read as an `if`) |
| §10.27 | a **meaning inferred from a destination** (`ok` named for the block it lands in) |

None is a variant of the others, which is the uncomfortable part: there is no single habit to
fix.

#### What to expect in the log, at the machine

```text
ok   expected immediately at link-up, before anything is commanded
OK   the same, for the head board
p    expected after 101w — if it does not come, the board never reports completion
```

- `ok` arrives, `p` does not → the root is in the board.
- `ok` does not arrive at all → the gantry has not linked up, and everything else is
  downstream of that.

#### A note on the design decision, which this supports

The head board's parameters (`p` frames) are sent **only** by `保存设置` in the vendor's
software too — a human clicking a button. So "one operator click after a reset" is not a
divergence from the vendor's design; it is already half of it. What the vendor automates is
the `:1000` half, and that is the half this project declines to automate, for the reason in
`docs/SAFETY-RESIDUALS.md`: the same reflex that would answer `ok` could answer `KK`, and
their names do not tell them apart.


### 10.39 ⚠ Which token answers `101w` is not established (2026-09-13)

§10.30c and §10.38 both name `p` as the reset-complete message, and the console watches for
it. That naming is **an inference, and it is stated more confidently in those sections than
the evidence supports**.

What is read from the IL:

- `p` jumps straight to `IL_eba48` and is the only token that clears `clb7o45D8W` on a normal
  path (§10.30c).
- `102w` — the `Z轴回零` button — is answered by `z1`…`z12`, one per nozzle (§10.19).

What is **not** read anywhere: `101w`, the reset sequence's last datagram, being answered by
`p` specifically.

#### The live alternative

`101w` is itself *inferred* to home the head's twelve Z axes — from its position as the reset
button's last act, and from the XY-home button afterwards requiring the head at origin
(§10.18). If that inference is right, then `101w` may be answered by the same twelve `z`
tokens that `102w` produces, and `p` may be something else entirely.

Two inferences stacked: `101w` homes the head (inferred) → therefore its completion is
reported by the token that clears the reset flags (inferred). ⚠ That is the shape this
document has had to withdraw four times.

#### What to do about it, which costs nothing

The console already shows all three separately — the twelve `z` chips, the `p` line, and
Link (`ok` / `OK`) — and the signal log counts every word since a Clear. **One run settles it
without a second experiment**: whatever arrives after `101w` is the answer.

The label was changed from "Reset complete (`p`)" to just `p`. The variant is still
`Inbound::ResetComplete`, because renaming a public type on a maybe is worse than a doc
comment saying plainly that the name outruns the evidence — which is what its documentation
now says.

⚠ And the hypothesis test is **unaffected**: "the board reports nothing after a reset" fails
if *any* of the three arrives, and none of them arriving is the finding either way.

### 10.40 The server's listener on UDP 6666: what it keeps, and what it never does (2026-10-20)

Production-cycle plan step 8, in `webui-server.ps1`. Both vendor boards send their reports to this
PC's UDP 6666 (§10.31). Until this step the server opened 6666 only inside a head reset, so a
report sent between resets was lost, and the first correction of it drained the socket only from
the main thread. The listener now opens 6666 when the server starts, in a runspace of its own
(`$boardRxWorker`), and keeps every report with its sender, the time it took it, and a sequence
number.

**One socket, bound exclusively.** `UdpClient(InterNetwork)`, `ExclusiveAddressUse = $true`, no
address reuse, a 50 ms receive timeout and a 1 MB receive buffer. While another program holds
6666, the bind fails and the listener tries again every second; the status says why
(`boards.problem_code`: `port_held`, `port_denied`, `bind_failed`, `socket_failing`, `not_started`,
`binding`, `stalled`). ⚠ **The vendor's own software holds the same port**, so the two cannot run
at once: while it is open, this server hears nothing, and the head reset and Reset are refused
before any frame (`board_reports_unbound`).

**Attribution is by source address, and only by it.** `$HeadIp` is the head board, `$GantryIp` the
gantry board, and anything else is `foreign`: counted, its last text and address kept, never queued
and never used. A report is never attributed by its content. ⚠ Nothing authenticates a UDP source
address: a device on either board's subnet that sends from that board's address is taken for it.

**What each text is** (`ConvertFrom-BoardReport`, case-sensitive, a pure function):

| text | kind | from | kept as |
|---|---|---|---|
| `t` | `heartbeat` | either | counted, never queued |
| `x,<X>,<Y>,s` | `gantry_pos` | gantry | counted, the latest kept; the vendor board's own counters, ⚠ never the gantry's position (the ZMC drives X, Y1 and Y2) |
| `z,<pulses>,s` | `z_pos` | either | queued; the head's is paired in the Z log |
| `z1` … `z12` | `z_home` | either | queued; the head reset counts the head's |
| `P`, `p` | `reset_done` | **head only** | queued; from the gantry it is a `word` |
| `ok` / `OK` | `link_up` | gantry / head | queued; the board's link-up (§10.38), shown as `restarted_at` |
| `x+` `x-` `y+` `y-` | `limit` | either | queued |
| `B` | `motion_end` | either | queued |
| `k` `d` `f` `jt` | `feeder_marker` | either | queued |
| `KK` | `start_request` | either | queued, counted, recorded; ⚠ **never acted on** |
| `by` | `widen_request` | either | queued, counted, recorded; ⚠ **never acted on** |
| `bc` | `outputs_request` | either | queued, counted, recorded; ⚠ **never acted on** |
| anything else | `word` | either | queued |

`KK` is the vendor's start command (§10.34), `by` asks for the rails to widen and `bc` for the
outputs. The vendor's software moves the machine on them. **This server does not**: no code that
names them can send a frame (`scripts/test_board_reports.ps1` §7), and each is recorded as
`board.motion_token` (`KK`, `by`) or `board.report` (`bc`) with `acted_on` false, so a board asking for
motion is seen.

**The queues.** One per board, 4096 deep, oldest dropped first and counted per board (`dropped`), so
a flood from one board cannot evict the other's reports. The main loop takes them in at every pass
(`Update-BoardReports`, from `Invoke-MachineTick`) and the head reset's wait takes them in directly
(`Read-HeadReport`). Each take is bounded to 256 reports, the oldest first by sequence number across
both boards, and the rest stay queued for the next pass: the request thread serves no STOP while it
takes reports in, so one take costs a STOP at most one batch (in one run of
`scripts/test_board_reports.ps1` under pwsh 7 on the build machine, 15 ms for the first take of a full
2 x 4096 backlog and 74 ms for the slowest of its 32; the whole backlog in one take, as the first
correction did it, took 352 ms there and 903 ms in the review's run; ⚠ none of this is measured under
Windows PowerShell 5.1 on the machine PC). A report's time stamp is the listener's, taken when it arrived, so a
report taken in a pass later is still timed by when it came. ⚠ The operating system can still drop a
datagram unseen, but only when more than the 1 MB receive buffer arrives while the listener's thread is
not running; the listener does not wait on the main thread.

**The head reset reads only the head's reports, and only new ones.** `Invoke-HeadInit` takes the
newest sequence number before its first frame, and counts only `z<n>` and `P`/`p` received after it
and from `$HeadIp`. A `p` from the gantry board can no longer complete a head reset, and a `P` left
over from an earlier reset cannot either. ⚠ §10.39 still stands: which token answers `101w` is not
established. The server accepts `P` or `p` from the head as the end of the reset because the plan
names both. The first on-machine head reset after this step shows what actually arrives after
`101w`, in three places: the reset's result and its `head.reset` journal row carry `reset_token` (the
text that ended it, `P` or `p`, or `""`), `heard` (every report from the head's address it read, in
order, 64 kept) and `since_seq`; `GET /api/board-reports` carries `recent.head` and `recent.gantry`,
each board's newest 64 reports (not the position stream or the heartbeats) with `seq`, `mono_ms`,
`utc`, `ip`, `port`, `kind` and `text`, oldest first; and `GET /api/head/z-log` gives the `101w`'s own
`seq`, so every report numbered above it arrived after it was sent. A gantry `p`, if one comes, shows
in `recent.gantry` with the gantry's address. The listener refuses the reset the same way while it
holds 6666 and has stopped reading it (`stalled`); that refusal says the port is bound but not read.

**The Z log** (`GET /api/head/z-log`). Every Z frame `Move-NozzleZ` handed to the network, the head
reset's `101w` when it was, and every stop's `106r` that was (`Get-ZLogStamp`: each command's time and
number are read just **before** its frame is sent, so every report the frame causes has a later time and
a larger `seq`; a frame that did not leave is never logged, and a `101w` that did not leave is said so in
the reset's result, `ok` false, `code` `head_reset_not_sent`, and it writes no lift state). A Z move whose frame
did not leave is still answered as sent, and its height is still recorded: that is open for hamed (`docs/SAFETY-RESIDUALS.md`,
2026-10-20, step 8, review 3). The reset's eight parameter frames and eight nozzle-output frames are each checked, and one that did not
leave is named in the reset's message; the reset still runs (review 3: refusing it is a decision for hamed). The
stop's `106r` is written after the stop's last board frame, so it
delays none of them. The head's `z,<pulses>,s` and `D` (a `word`) reports are paired to the newest command
whose stamp is earlier than each one's **arrival** (the listener's time stamp, not the time the main thread
took it in). A lift's report after a STOP is therefore paired with the `106r` and timed from it.
⚠ **The pairing is by time only**: `z,<pulses>,s` names no nozzle, so which lift spoke is a guess
whenever two Z commands are close together. It is a record. Nothing is decided from it, and a report
is not proof of a height.

**What the status shows** (`/api/status` `boards`, and `GET /api/board-reports`): whether 6666 is bound
and why not; per board, the count, the age of the last report, the rate over the last second or more,
the last non-stream word and its kind, `restarted_at` (the last link-up word), and the drops; the
foreign senders; the motion tokens with `acted_on` false. `GET /api/board-reports` adds `recent`,
above; `/api/status` does not carry it, to keep the page's poll small.

⚠ None of this is a safety function, and none of it changes the machine's protection: a
single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock;
no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards
acknowledge nothing, so a report is what a board said and never proof that anything moved; and the
effect of `106r` on a Z lift is unproven.
