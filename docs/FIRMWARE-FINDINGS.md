# Firmware findings — disassembly of `Template.hex` (2026-09-06)

The machine owner extracted and disassembled the live controller firmware
(`Template.hex`, ~47 KB, an STM32F407 image: reset `SP = 0x200086D0`, vector base
`0x08000000`) and reported the results below. **These overturn several assumptions the
code and even the legacy reverse-engineering report were built on**, so — as with
`HARDWARE-FINDINGS.md` — every item is graded by how it is established.

- **FIRMWARE** — read out of the disassembled image (vector table, literal pool, string
  and symbol tables, handler disassembly). Strong: the same conclusion is corroborated by
  several independent parts of the image, and by the RJ45+PHY visible in the board photo.
- **PHYSICAL** — still needs a meter or an eyeball at the machine; the firmware narrows
  it but cannot settle it.

> **Provenance caveat.** This session did **not** reproduce the disassembly — the `.hex`
> is not in the repository. The findings are the owner's, taken at face value because the
> evidence chain they describe is multi-source and mutually consistent. Where a finding
> drives a code change, the change waits on the protocol capture (Part D below) that will
> confirm it in traffic, not on this document alone.

---

## Finding 4 (headline) — the host link is Ethernet/UDP, not serial · FIRMWARE

The PC↔controller link is **UDP over Ethernet**, not RS-232. This is the single most
consequential finding, and the evidence is layered:

- **MCU side:** `ETH_MAC` (7 literal-pool references), `ETH_DMA` (13), and a populated
  `ETH_IRQHandler` (IRQ 61). Three hard-coded IPv4 addresses appear as byte literals:
  - `c0 a8 01 74` → **192.168.1.116** (the board)
  - `c0 a8 01 01` → **192.168.1.1** (gateway)
  - `c0 a8 01 6a` → **192.168.1.106** (the controller PC)
- **PC side (from the .NET assembly's TypeRef table):** `System.Net.Sockets.UdpClient`,
  `System.Net.IPEndPoint`, `System.Net.IPAddress` — and **no reference to
  `System.IO.Ports`** at all. The application has no way to open a COM port. PDB symbols
  name the wire calls: `sendxy`, `sendza`, `Receive`, `recv`.

`USART1` exists in the firmware (IRQ 37) but is **not** the PC link (the PC never speaks
serial); it is something else — a debug console or a sub-board, unconfirmed.

The Windows **file share** reached earlier sits on a different NIC and subnet (the
`192.168.0.x` network) from the `192.168.1.x` **control** network. The two reconcile, they
do not conflict. (The file-share host's address is deliberately not recorded here.)

**Impact on the codebase — significant:**

- `smt_contract::runtime_contract::SerialLinkProof` and the whole `smt-link` crate model
  **UART** health — checksum validity of a framed serial stream, byte-framing hazards,
  frame-sequence gaps at 115200 baud. A UDP transport has a *different* health model:
  datagram loss, application-level sequence numbers, round-trip latency — but no
  byte-level framing or serial-checksum concern (UDP carries its own checksum and message
  boundaries). `SerialLinkProof` needs a sibling (`UdpLinkProof`, say); the *contract*
  layer was designed to absorb exactly this kind of substitution, but it is not free.
- **`CLAUDE.md`'s core timing premise is void.** It argues "115200 baud physically caps
  frame throughput well below 4 kHz, so do not assume a fast control loop." Over 100 Mbit
  Ethernet that ceiling does not exist. The streamed-trajectory design is still sound and
  still desirable, but the *reason* given for it was the wrong constraint.
- The legacy report (`legacy-system-report.md` §"Physical Interface": "RS-232 / UART,
  115200 bps, 8-N-1") is **wrong on the transport**. It is a reverse-engineering artifact,
  not ground truth; this is the second time parsing the real machine has corrected it.

**Upside:** the protocol capture becomes far easier and non-invasive — Wireshark on the
`192.168.1.x` network, no hardware tap, no driver installed on the Windows box. See the
rewritten [CAPTURE-GUIDE.md](CAPTURE-GUIDE.md). This closes the biggest open gap in the
project with one pcap.

## Finding 1 — there is no vacuum ADC in the control loop · FIRMWARE

The firmware **never reads an analog vacuum pressure**:

- `ADC1` / `ADC2` / `ADC3`: zero references in the literal pool (all 25 *other*
  peripherals the firmware uses appear there).
- No ADC base address built inline via `MOVW`/`MOVT` anywhere in the image.
- IRQ 18 (ADC) is not implemented.

So pick confirmation on this machine is **optical only** — via digital inputs — not
pneumatic. The `156` seated / `150` trip thresholds (`gdsj.txt`) are stored by the PC
software and applied by **nobody**; the report's "pressure ADC interlock" describes a
function the controller does not perform.

**Impact:** `smt_contract::pneumatic` (`VacuumInterlock`, `VacuumThresholds`,
`VacuumReading`, the `PickPhase` state machine) and `FaultCode::VacuumDrop` model a sensor
the current controller does not read. This does **not** automatically mean the code is
wrong to keep — adding real vacuum sensing would be a genuine *improvement* over
optical-only detection of a dropped 0402 — but that is a **product decision for the
owner**, not something to silently gut or silently keep. Recorded as a design fork, not a
resolved fact.

Note this also settles the earlier "shared vs per-head vacuum sensor" residual in a
blunter way: the controller reads *no* vacuum channel at all. Whether a transducer exists
unwired on the manifold is still PHYSICAL, but it is not in the loop today.

## Finding 3 — six pulse channels; the heads are select, not per-head pulse · FIRMWARE

The firmware generates step pulses on exactly **six** channels, each by software toggling
a pin inside a timer ISR and rewriting `ARR` every interrupt:

| Timer | STEP pin |
|---|---|
| TIM2  | PA0 |
| TIM3  | PA3 |
| TIM5  | PA4 |
| TIM7  | PC2 |
| TIM9  | PF9 |
| TIM10 | PF10 |

**TIM2, TIM3 and TIM5 all read `ARR` from one shared RAM word** → coordinated X/Y motion
at a common feed rate, exactly the master-ticker pattern.

Eight heads with independent STEP+DIR would need **16 signals and 8 generators**. There
are six. The ~95 single-bit outputs on ports B/C/D/E/F/G are **level lines**
(DIR / enable / **head select** / valve), not pulse trains. So the per-head nozzle Z is
**select-plus-shared-pulse, not eight independent generators.**

**Impact:** the `IndependentStepGen<HEADS>` group I added (commit `cc7ff4c`) modelled 8
independent head-Z generators. Six shared channels contradict that — the real topology is
closer to the original `AXES = 4` (X/Y/Z/R) with the two spare channels as-yet unassigned
(Y2 and one head-Z generator are both candidates). The generalisation was not wasted —
the *coordinated* generator for X/Y is exactly right, and `IndependentStepGen` may still
model whatever the spare channels drive — but **the channel→axis map cannot be finalised
without the UDP protocol decode.** Do not rewire `AXES` on inference.

**Correction:** the legacy report's "`CMD_MOVE_AXIS` → STM32 TIM1/TIM8 PWM registers" is
**wrong**. TIM1 and TIM8 have one reference each and no IRQ; the pulse timers are
TIM2/3/5/7/9/10, driven by software toggle, not hardware PWM.

## Finding 5 — limit / home inputs are Active-LOW · FIRMWARE (with a PHYSICAL caveat)

The firmware pre-sets the input pins high as a group (`GPIO_SetBits(GPIOF, 0x00EF)`), then
reads. Each EXTI handler proceeds only when the pin reads **0**, behind a two-stage
software debounce:

```
EXTI_ClearITPendingBit(line)
delay(~2000); read pin -> if 1, exit
delay(~1000); read pin -> if 1, exit
# act only if still 0
```

Input pins: **PF0, PF1, PF2, PF3, PF5, PF6, PF7, PB8, PC13, PC14, PE4, PG10** (12 total —
which is also why there are not 8 spare digital inputs for per-head vacuum switches).

⚠ **PHYSICAL caveat:** this is the polarity *at the MCU pin*. If an optocoupler sits
between the field connector and the pin it may invert the sense. Confirm with a multimeter
before trusting Active-LOW end to end.

## Finding 6 — no encoder returns to the MCU · FIRMWARE

The firmware tracks position by **counting the pulses it generated itself** (state at RAM
`0x200000AC` / `0x200000B0`), not by reading a counter. **No timer is in quadrature encoder
mode.** If the Haijie drives are closed-loop, that loop closes **inside the drive**; the
controller runs the axes effectively open-loop from its own vantage.

**Impact:** the controller **cannot detect gantry racking** (there is no Y1/Y2 feedback to
compare), and following-error detection at the MCU is impossible — which retroactively
justifies `axis_feedback` returning `None`, but for a blunter reason than "R might be a
stepper": *no* axis reports position back to the MCU. Whether Y is even dual-motor does
not come from the firmware — six channels for four axes leaves two spare, of which Y2 is
one candidate, but the assignment needs the protocol decode.

## Finding 2 — R axis is central-or-shared, not eight independent · FIRMWARE + PHYSICAL

Eight independent hollow-shaft rotation steppers would need eight generators. There are
six, shared with X/Y/Z. And the PC sends **`sendza`** — one packet carrying Z *and* angle
together — not eight per-head rotations. So R is either **one central motor** (belt/gear to
all nozzles) or **shared pulse with head select**, not eight independent drives. Which one
is PHYSICAL: look for a belt or gear train on the head carriage.

---

## What changes in the code, and when

| Area | Built on | Firmware says | Action |
|---|---|---|---|
| `SerialLinkProof`, `smt-link` | UART @115200 | UDP/Ethernet | Add a UDP link-health proof; **after** the capture confirms the app protocol. Keep the serial path until then. |
| `pneumatic::VacuumInterlock` etc. | pressure ADC interlock | no ADC read; optical pick | **Owner decision:** match legacy (optical) or *add* vacuum sensing. Do not gut silently. |
| `stepgen` groups, `AXES` | 8 independent head-Z | 6 shared pulse channels | Finalise the channel→axis map from the UDP decode; likely nearer `AXES=4` + spares. |
| `axis_feedback` | encoder or `None` | no encoder to MCU | `None` for all axes is the honest default; confirm drives are closed-loop internally. |
| CLAUDE.md timing premise | 115200 caps the loop | 100 Mbit link | Premise void; streamed trajectory still wanted, for a different reason. |

**Deliberately not changed tonight.** None of the model rewrites above are done in this
commit. Two reasons hold for all of them: this session cannot verify the disassembly, and
the channel→axis map and the exact app protocol both need the capture. Recording the
findings and correcting the capture plan is the safe, durable step; the rewrites are
surgical once the pcap exists.

## The one thing to do next, at the machine

Run the capture — now a **Wireshark session on the `192.168.1.x` control network**, per
the rewritten [CAPTURE-GUIDE.md](CAPTURE-GUIDE.md). It confirms Finding 4 in traffic,
recovers the `sendxy` / `sendza` payload layout (closing the position-encoding gap), and
reveals the channel→axis assignment that unblocks the step-gen model. One pcap closes more
open questions than anything else available.
