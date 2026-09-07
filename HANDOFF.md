# SMT Platform — Session Handoff

**Date:** 2026-09-07 · **Branch:** `udp-decode-clean` (pushed to `github.com/QodeXcli/smt-linux`)
**Machine:** Guangzhou Li Fei SMT (control software `DSznkj12T`, STM32F407, Ethernet/UDP)

The goal of this session: reverse-engineer the machine's control protocol from the wire,
extract all its data independently of the vendor software, and start the Rust host that
replaces that software. All three are done or well underway.

---

## 1. The control protocol — decoded from live captures

Full detail in `docs/udp-protocol.md`. Confirmed **on the wire**, not inferred:

| axis / thing | command | scale | source |
|---|---|---|---|
| **X** | `00` + `mm×100` + `x`  (e.g. `001000x` = +10.00 mm) | **100 units/mm** (unit = 0.01 mm) | captured |
| **Y** | `00` + `mm×100` + `y` | 100 units/mm | captured |
| **Z** | `00` + `mm×100` + `z` | 100 units/mm | **inferred** from X/Y (confirm from a pick-place) |
| **rail width** | `10` + units + `B` (`1012800B`) | unit 0.01 mm; board-size→width map **open** | shape captured |
| **R (rotation)** | fixed non-scalable class (`10188q`/`WW`) | angle scale **open** | needs pick-place |

- **Transport:** UDP. PC → controller **:1000** (commands), controller → PC **:6666**
  (telemetry). ASCII text, one datagram per command, **no `0xAA55` frame** (that was the
  RS-232-era assumption — disproven from both the host `.exe` and the STM32 firmware).
- **Telemetry:** while moving, the controller streams `x,<Xunits>,<Yunits>,s` at ~45 Hz
  plus short markers (`k`/`d`/`f`/`x+`/`y+`, `CA`/`Ca` for the rail). Live X/Y position
  is available for free.
- **Sign:** negative distance → a literal `-` in the ASCII.

**Captures preserved** in `captures/` (X jogs) and on the `archive/smt-baseline` branch.

---

## 2. The Rust host — what runs today

In `smt-link` (`cargo run -p smt-link --bin ...`):

- **`manual`** — a manual-control console over the real UDP link, the replacement for the
  vendor's `手动控制` panel. Dry-run by default; `--send` arms real motion.
  `manual -- 192.168.1.116` → prompt: `x 5`, `y -10`, `z 1`, `rail 12800`, `pos`, `quit`.
- **`jog`** — one-shot jog, dry-run by default, `--send` to move.

In `smt-app`:

- **`udp-run --ip <controller>`** — runs the full supervisory chain (contract →
  supervisor) over the live UDP link, commanding no motion. Arm is refused unless every
  proof is healthy — the safety chain demonstrated over the real transport.

Codec (`smt_link::udp`): `encode_jog`, `encode_rail`, `parse_telemetry`, `UdpLink`,
`UdpHealth` (produces the contract's link proof from real measurements). All locked to
captured ground truth by tests.

---

## 3. The serial → UDP migration (this session's big change)

The capture proved the link is UDP, so the contract's serial-only `SerialLinkProof` was
modelling the wrong transport. Migrated across the whole stack, all green:

- `smt-contract`: `SerialLinkProof` → **`LinkProof`**; the serial-specific `baud_rate`
  field → a **`LinkTransport { Serial{baud} | Udp{command_port,status_port} }`** enum.
  Eval logic (timeout / RTT / corruption / gaps) was already transport-agnostic — nothing
  in the logic changed. Renamed `ProofBundle.serial_link → link`,
  `MissingProof::SerialLink → Link`, `DegradationReason::SerialLink{Slow,Degraded} →
  Link{Slow,Degraded}`.
- `smt-link`: the serial engine keeps its name (a legit serial path) and now emits
  `LinkProof{transport:Serial}`; new `UdpHealth` emits `LinkProof{transport:Udp}`.
- `smt-supervisor` / `smt-app`: updated to the renamed proof + the `udp-run` entry point.

---

## 4. Data extracted — independent of the vendor software

The vendor GUI is just an editor over text files; all of it is parseable and **`smt-migration`
already parses it** (45 tests): 80 feeder positions, per-head nozzle table, panel array,
package library, camera calibration, vacuum threshold, and machine params **including axis
velocity/acceleration limits** (the Gate-2 numbers, e.g. `20000`/`500` in `xjsj.txt`).

**Irreplaceable data preserved** on branch `archive/smt-baseline` (local, not pushed —
proprietary):
- Production jobs `yunji正.txt`, `yunmi反101.txt` (Desktop-only, not on the share).
- Component shape models (`0201`, `SOT-23-3`, `SOT-363`, `QFN20`, `CONN-SMD`).
- `snap_00_baseline/` — a full 44-file image of the `SMT` share.

---

## 5. Repo state (verified)

- **Tests:** whole workspace **395 passed, 0 failed** (incl. `smt-vision`).
- **clippy:** clean across the workspace.
- **git:** working tree clean; all commits on `udp-decode-clean` pushed. The secret-bearing
  `udp-protocol-decode` branch was **deleted** from the remote (it carried `dsznkj.bf`
  licence fingerprint, `Uninstall.ini` account name, and an un-redacted report).

---

## 6. Open items / next steps (not defects)

1. **Live-validate `udp-run` / `manual`** — this Linux host can't route to the controller's
   `192.168.1.x` segment, so the send→move→telemetry loop must be run **once from the
   Windows PC** (or a host bridged to that segment) to close the loop. Safe: commands no
   motion by default.
2. **Merge `udp-decode-clean` → `main`** — the migration renamed core contract types
   shared with the other Claude session's work. Coordinate the merge (the other session
   already picked up and CI-formatted the migration — commit `fmt: format the serial→UDP
   migration`).
3. **R angle scale + rail board-size→width map** — fall out of one real pick-place capture,
   whenever a normal job is run. No special setup needed.
4. **Full job execution** — the supervisor arms only when motion/perception/config/evidence
   proofs are produced too; producing those from real hardware is the path to placing a
   board from our code.

---

## 7. Safety (non-negotiable, per CLAUDE.md)

Hardware E-stop **is now installed** (NC mushroom in series with the drive contactor,
2026-09-07). One acceptance test remains: confirm the axis stops with the MCU held in
reset. `SafetyState` stays `SoftwareOnly` — it's a power-path interlock, not a monitored
STO. See `docs/commissioning-gates.md` for that and the flash-restore gate (prove you can
restore the current firmware **before** erasing it — RDP state first).
