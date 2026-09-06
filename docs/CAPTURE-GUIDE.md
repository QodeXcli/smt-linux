# Capture guide — recovering the protocol from the working machine

Everything `smt-protocol` refuses to guess is recoverable from a few minutes of logged
traffic. This is how to get it.

> **This is the one irreversible step in the whole project.** It can only be done while
> the legacy machine is still working and untouched. Once its software or firmware is
> replaced, the traffic that defines the protocol no longer exists to be recorded.

## Why this cannot be done remotely

The machine sits on a private LAN at a fixed local address. Anything running outside that
network — including an AI assistant in a cloud container — has no route to it: a
connection attempt to its SMB ports simply times out, because the address is not routable
from outside the shop floor. Credentials do not change that; there is no path for them to
travel over.

Separately, the important half of this job is not a file copy at all. The serial capture
requires the machine to be **physically running production** with a logger attached and
someone recording what the operator did. That is hands-on work regardless of who has
network access.

## Part A — the parameter files

Copy these six files off the controller PC, byte for byte, and hash them. The hashes
become the provenance of the whole calibration migration.

| File | Contents |
|---|---|
| `fdsj.txt` | Feeder slot coordinates |
| `pbsj.txt` | PCB table height-warping grid — **the 100 Z values, which the report omits** |
| `xjsj.txt` | Camera centre, pixel scale, distortion coefficients |
| `xzsj.txt` | Nozzle baselines and offsets |
| `gdsj.txt` | Vacuum thresholds |
| `fzku.txt` | Component footprint library |

On the Windows machine:

```bat
certutil -hashfile fdsj.txt SHA256
```

Copy the `.hex` firmware image and the main executable too, if they are accessible. They
are the fallback if the serial capture proves unreadable.

**Do not edit anything on that machine.** Copy only.

## Part B — the serial capture

### Recommended: a passive hardware tap

Use an RS-232 "Y" monitor cable or a passive tap into a second PC running a terminal
logger. It sees the traffic without the production machine knowing anything happened.

This is the recommended route because **it installs nothing on the only working machine
you have.** A software port monitor means installing a filter driver on a Windows 7 box
running your production line; if that goes wrong you have lost the machine and the data
in the same afternoon.

A tap also gives you the two directions on separate channels, which matters — see
"one direction per file" below.

### Alternative: a software port monitor

If no tap is available, a COM-port monitoring utility can log the port while the legacy
application holds it. Accept that this modifies the production machine, and take a full
disk image first.

### Capture settings

- 115200 baud, 8-N-1 — the documented configuration.
- **Save raw bytes, not hex text and not a timestamped CSV.** The analyser reads a raw
  byte dump. Most loggers default to a formatted view; find the "save as binary" option.
- **One direction per file.** Host→MCU and MCU→host interleaved in one buffer halves the
  analyser's signal, because a reply arriving mid-command looks like corruption. Name
  them clearly, e.g. `capture-host-to-mcu.bin`.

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
than a normal production day — but note that **there is no hardware E-stop on this
machine** (see [SAFETY-RESIDUALS.md](SAFETY-RESIDUALS.md)). Stay clear of the gantry, and
do not attempt to inject frames into the link while the legacy software is driving it. A
passive tap cannot transmit; that is another reason to prefer one.
