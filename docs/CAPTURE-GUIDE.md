# Capture guide — recovering the protocol from the working machine

Everything `smt-protocol` refuses to guess is recoverable from a few minutes of logged
traffic. This is how to get it.

> **This is the one irreversible step in the whole project.** It can only be done while
> the legacy machine is still working and untouched. Once its software or firmware is
> replaced, the traffic that defines the protocol no longer exists to be recorded.

> **Transport update (2026-09-06).** The disassembled firmware and the PC application
> both show the control link is **UDP over Ethernet on the `192.168.1.x` network**
> (board `192.168.1.116`, PC `192.168.1.106`), **not** the RS-232 link the legacy report
> describes — see [FIRMWARE-FINDINGS.md](FIRMWARE-FINDINGS.md). This guide's capture
> mechanics (Part B) are rewritten accordingly. The value-recovery choreography (Part C)
> is transport-independent and unchanged. **This makes the capture easier**: Wireshark,
> no hardware tap, nothing installed on the production PC.

## Why this cannot be done remotely

The machine sits on a private LAN at a fixed local address. Anything running outside that
network — including an AI assistant in a cloud container — has no route to it: a
connection attempt to its SMB ports simply times out, because the address is not routable
from outside the shop floor. Credentials do not change that; there is no path for them to
travel over.

Separately, the important half of this job is not a file copy at all. The traffic capture
requires the machine to be **physically running production** with a capture point on the
control network and someone recording what the operator did. That is hands-on work regardless of who has
network access.

## Part A — the parameter files

Copy these six files off the controller PC, byte for byte, and hash them. The hashes
become the provenance of the whole calibration migration.

| File | Contents |
|---|---|
| `fdsj.txt` | Feeder slot coordinates |
| `pbsj.txt` | Panel array — 100 board X/Y positions (**not** a height grid; the report was wrong) |
| `xjsj.txt` | Camera centre, pixel scale, distortion coefficients |
| `xzsj.txt` | Nozzle baselines and offsets |
| `gdsj.txt` | Vacuum thresholds |
| `fzku.txt` | Component footprint library |

On the Windows machine:

```bat
certutil -hashfile fdsj.txt SHA256
```

Copy the `.hex` firmware image and the main executable too, if they are accessible. The
firmware has already been disassembled once ([FIRMWARE-FINDINGS.md](FIRMWARE-FINDINGS.md));
keep the originals hashed alongside the parameter files.

**Do not edit anything on that machine.** Copy only.

### Preservation status — corrected 2026-09-07

An earlier revision of this guide warned that nine calibration artefacts were "not
copied". **That was wrong**, and the correction matters because it was sending people to
re-derive things that already exist. The whole SMT install folder was archived to branch
`udp-protocol-decode` under `legacy/workspace_smt/`, and every one of them is present:

| Artifact | Status | Why it matters |
|---|---|---|
| `Mark.tup`, `xz.tup`, `xz0.tup` | ✅ **preserved** | The Halcon calibration tuples — the migration's gap record names these as **the authoritative distortion model**, `xjsj.txt`'s coefficients being a redundant copy of unstated polynomial form. |
| `mark.shm`, `lingdianmark.shm`, `mbd.shm`, `fbd.shm`, and the `fdmb*.shm` feeder models | ✅ **preserved** | Trained Halcon shape models named by `smt_vision::matcher`; retraining would need reference images that may no longer exist. |
| `tpsj.txt`, `slpsj.txt`, `dqzb.txt`, `xzbsj.txt`, `dqh.txt`, `buliaoqu.txt` | ✅ **preserved, still no parser** | Never migrated; contents unknown. Preserved is not the same as understood. |
| `Template.hex` | ✅ **preserved** | The controller image, already disassembled. |
| **The Desktop production job** (`…\Desktop\<job>\…`) | ❌ **NOT preserved** | The SMB share exposes only the install folder, so the operator's Desktop is out of reach from the network. This genuinely needs a disk image or a manual copy during the field session. |
| `capture.pcapng` | ❌ **not captured** | The one genuinely irreversible item — see Part B. |

> **Still do not wipe the controller PC** until the two ❌ rows are dealt with. The
> install folder is safe; the Desktop job and the capture are not.

### ⚠ Do not merge the archive branch into `main` unchecked

`udp-protocol-decode` archives the install folder verbatim, so it carries material that
`main` deliberately excludes:

- `legacy/workspace_smt/dsznkj.bf` — contains the software **licence fingerprint**.
- `legacy/workspace_smt/Uninstall.ini` — contains the Windows **account name and path**.
- its `docs/legacy-system-report.md` is the **un-redacted** original; `main`'s copy has
  the account details removed, so a merge would *re-introduce* them.

Treat that branch as a **private archive**, and bring across only the analysis work
(`tools/`, `docs/udp-protocol.md`) rather than merging it wholesale.

## Part B — the network capture

The controller PC talks to the board over **UDP on the `192.168.1.x` control network**.
The capture is a Wireshark session; the only questions are *where* to put the capture
point and *how* to keep the camera out of it.

### Recommended: a mirror port or a passive Ethernet tap

Put a second PC on a **SPAN/mirror port** of a managed switch carrying the control link,
or on a **passive Ethernet tap** inline with the board's cable, and run Wireshark there.
The production PC is untouched.

This is the recommended route for the same reason the serial tap was: **it installs
nothing on the only working machine you have.** A capture driver on the Windows 7
production box is a filter driver on your production line; if that goes wrong you have
lost the machine and the data in the same afternoon.

### Alternative: Wireshark on the controller PC

If no mirror port or tap is available, install Wireshark/Npcap on the controller PC and
capture on the NIC that carries `192.168.1.x` (**not** the `192.168.0.x` file-share NIC).
Accept that this modifies the production machine, and take a full disk image first.

### Capture settings

- Save as **pcap/pcapng**. Do not export to text or CSV; the payload bytes are what matter.
- Capture filter: `host 192.168.1.116` — the board. Both directions may go in **one
  file**: unlike serial, UDP datagrams carry source and destination addresses, so
  host→board and board→host are separable after the fact. The old "one direction per
  file" rule no longer applies.
- **Keep the camera out.** The Hikvision camera is also GigE/UDP and may share the NIC;
  its streaming (GVSP) traffic is enormous and will bury the control link. The board-host
  filter above excludes it; once the control port is visible, tighten to
  `host 192.168.1.116 and udp port <that port>`.
- Note the UDP port(s) in use and whether each command is one datagram — both are inputs
  to adapting the analyser (Part D).

## Part C — what to do while it records

A capture of random production is enough to recover the *checksum* and the *payload
lengths*. It is **not** enough to recover what the payload bytes mean. For that, the log
must contain movements whose values you already know.

Run this sequence and write down the time and the exact value of each step:

| # | Action | What it pins down |
|---|---|---|
| 1 | Home all axes | The homing command, which the report does not list at all |
| 2 | Jog **X** by exactly +10.00 mm | Baseline for the position encoding |
| 3 | Jog **X** by exactly +20.00 mm | Does the payload double? → linear value, not an opcode |
| 4 | Jog **X** by exactly +100.00 mm | Distinguishes `f32` from fixed-point from step count |
| 5 | Jog **X** by exactly −10.00 mm | Reveals the sign convention |
| 6 | Repeat 2–5 for **Y**, **Z**, and **R** | **Required** — the axis sub-ID encoding cannot be identified unless all four axes appear |
| 7 | Pick one 0603 from a feeder | Vacuum command, feeder trigger, settle timing |
| 8 | Pick one TQFP32 | The IC path, with its longer settle |
| 9 | Place both | Purge pulse |
| 10 | Trigger a vision alignment | The vision command's payload |
| 11 | Let it run a real board end to end | Realistic frame mix and volume |

Step 6 is the one people skip. Without all four axes in the log, the analyser reports
`axis sub-ID encoding: undetermined` rather than guessing — because sub-ID `0x01` is
axis X under one candidate encoding and axis Y under another, and a wrong guess silently
addresses the wrong axis.

Steps 2–4 are what turn "the payload is 4 bytes" into "the payload is a little-endian
`f32` in millimetres". Nothing else recovers that.

## Part D — run the analyser

```sh
cargo run --example analyse-capture -- capture-host-to-mcu.bin
```

> **Adaptation needed.** `analyse-capture` was written for a *raw serial byte dump* and
> looks for the `AA 55 … 0D 0A` framing in a continuous stream. Over UDP each datagram is
> already a message boundary. First extract the payloads from the pcap
> (`tshark -r capture.pcapng -Y 'udp' -T fields -e udp.payload`) and inspect them:
> if the `AA 55` framing lives **inside** each payload, the analyser works on the
> concatenated payloads as-is; if the application uses a different layout, the framing
> assumptions are moot and the analyser needs a datagram-aware mode. Either is a small
> follow-up once a pcap exists — do not guess which before seeing one.

It reports which of the nine checksum conventions the traffic uses, the payload length
per command, the axis encoding, and every warning worth knowing. Example output on a good
capture:

```
VERDICT: xor/cmd..payload  (margin 74% ahead of the runner-up)

payload lengths observed per command:
  0x01 CMD_GET_STATUS       0B x60
  0x10 CMD_MOVE_AXIS        4B x60
  0x30 CMD_VALVE_CTRL       1B x12

suggested payload length table: 3 command(s)
axis sub-ID encoding: zero-based

conclusive enough to build a length table from: yes
```

If it says **ambiguous**, the capture is too short or too uniform — run it longer with
more varied movement. If it says **inconclusive**, the file is probably hex text rather
than raw bytes, or the baud rate was wrong.

Watch for the `TrailerInsidePayload` warning. It means real frames in your traffic carry
`0D 0A` inside the payload, which is the framing hazard occurring in practice: without a
payload-length table a reader would cut those frames in the wrong place, with a one-byte
checksum as the only guard. The count tells you how often.

## Part E — what still needs a human afterwards

The analyser recovers *structure*. Turning structure into *meaning* is the correlation
work: line up the frames from steps 2–5 against the millimetre values you wrote down and
determine whether four payload bytes are an `f32`, a fixed-point value, or a step count.
That is a spreadsheet and twenty minutes, and it cannot be automated without the ground
truth only the operator has.

## ⚠ Safety while capturing

The machine will be moving under its own legacy software throughout. That software is
unchanged and is the one that has been running the line, so this is no more dangerous
than a normal production day. The E-stop is fitted and working (see
[SAFETY-RESIDUALS.md](SAFETY-RESIDUALS.md)), but it needs you to press it: stay clear of
the gantry, keep it in reach, and
do not attempt to inject datagrams into the link while the legacy software is driving
it. A mirror port or passive tap cannot transmit; that is another reason to prefer one.
