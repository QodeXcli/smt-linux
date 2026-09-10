# Live UDP validation — the Rust host drove the real machine (2026-09-10)

**Milestone: `smt-link` / `smt-app` drove the real controller over UDP, through the vendor
firmware, with no firmware reflash.** This is the near-term path in
[udp-protocol.md](udp-protocol.md): the host speaks the controller's own protocol, so the
machine runs under our software while the STM32 keeps its factory firmware.

## Setup

- The STM32 controller (`192.168.1.116`) was cabled **directly** to a Linux box (no switch);
  the box took the controller-side IP **`192.168.1.106`** on that wire. The vendor Windows
  PC was **not** on this wire (it reaches the box only over Wi-Fi), so the host was the sole
  master on the link.
- Tools: `smt udp-run --ip 192.168.1.116` (zero-motion supervisor + telemetry listen) and
  `smt-link`'s `jog` binary (dry-run by default; `--send` moves).

## Confirmed live

- **Two-way link works.** A jog command was accepted and the controller streamed telemetry
  back; `smt_link::udp::parse_telemetry` decoded it correctly.
- **The host must be at `192.168.1.106`.** The controller streams telemetry only to that
  configured host IP — at `.50` nothing was received; at `.106` it arrived. (Firmware-side
  destination, not sender-based.)
- **No enable/handshake is needed.** A bare jog moves the machine; the vendor software sends
  no separate arming command before jogging (confirmed in the `xyz` capture — first packet is
  a jog and it moves).
- **Real motion, both directions, X axis:** a `−10 mm`, `−100 mm`, and `+100 mm` X move all
  executed and were confirmed by eye and by telemetry, with a clean
  **accelerate → cruise → decelerate** profile.

## Protocol confirmations (live + `captures/xyz.pcap`)

| item | finding |
|---|---|
| jog command | `00<±N>x` / `00<±N>y`, `N` in **0.01 mm units** (1 mm = 100). Negative is a **literal ASCII minus**: `00-1000x` = X −10 mm. Confirms the open §6.3 sign question. |
| direction | **X+ = right, X− = left** (physically confirmed). |
| telemetry | `x,<X>,<Y>,s` streamed to `PC:6666` **during a move**, ended by a `d` datagram. |
| telemetry meaning | the streamed X/Y is the **current jog's progress (0 → ±target)**, not absolute machine position — each jog's stream restarts near 0. |
| idle | the controller does **not** stream when idle — only during a commanded move. |
| home/park | the machine parks at **`0,0` = the home/positive corner**; the workspace is negative (limits X −660 / Y −430). A `+X` jog from `0,0` hits the edge; the workspace is reached with `−X`. |

## Consequences for the host

- **Track absolute position by accumulating jog deltas** (or find an absolute-position query):
  `MotionTracker` must sum commanded moves, since the telemetry stream is per-jog relative.
- **Bind/host at `192.168.1.106`** (the controller's configured peer) to receive telemetry.
- **`jog`/`manual`/`program` stay dry-run by default** — a real gantry moves on `--send`.
- **Z / R (port 2000) are still not captured** — a port-2000 pick-place capture is the
  remaining protocol gap, along with any homing command.

## Still open

- The STM32 firmware backup (ST-Link read-out) is unrelated to this and still pending —
  independent of running the machine over UDP, which touches no firmware.
