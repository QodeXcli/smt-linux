# Servo check worksheet — 2026-09-20

A fill-in sheet for localising the fault recorded in `HARDWARE-FINDINGS.md` §3f: the `X`
drive latched in `Er-4` and motionless, the two `Y` drives counter-rotating at equal
magnitude (`r 190` / `r -190`), couplings open, encoder cable four-conductor serial.

Work top to bottom. Each step has a **pass/fail that rules something in or out**, and a
blank to write the answer in. Send the filled sheet back rather than a summary — the raw
readings are what this project can act on.

---

## ⚠⚠ Read this before running anything: **no command here can test a servo**

This matters more than any step below, and it is the reason the sheet is split in two.

The chain is `host → UDP → gantry board → step/direction pulses → servo drive → motor`.
It is **one-way past the board**. `FIRMWARE-FINDINGS.md` Finding 6: **no encoder returns to
the MCU** — the controller runs the axes open-loop from its own vantage. So the
`x,<n>,<n>` telemetry this software decodes is **the board's own commanded count, not a
measurement of where the machine is**. `console`'s position display says so in its own
header: position is *tracked by accumulating jogs*.

Consequences, stated plainly:

- ✅ Software **can** prove: the board is reachable, it is streaming, it accepts a
  datagram, and it acted on one.
- ❌ Software **cannot** prove: that a motor turned, that it turned the right way, that it
  turned the right amount, or that a drive is healthy. A perfectly clean run of every
  command in Part A is exactly what a machine with three dead motors would also produce.
- ❌ And **no tool in this repository can jog `Y1` and `Y2` separately.** That is
  deliberate, not missing: `encode_jog` takes `Axis::X | Axis::Y`, and
  `stepgen::GantryAxis` has a single logical `Y` driving both step pins from one register
  write, so "step `Y1` only" is unrepresentable. It is the racking prevention described in
  `SAFETY-RESIDUALS.md`. A `Y1`-vs-`Y2` question therefore **cannot** be answered from the
  host at all; it is answered at the drive faces.

**So Part A localises the fault to board-side or drive-side. Part B is what actually
checks a servo, and it needs a multimeter and the drive's own display.**

---

## Part A — the command list (board side)

Run from the host on the controller's segment (`192.168.1.106` → gantry `192.168.1.116`).
Every command is a dry run until it is armed; the dry runs are listed first on purpose.

### A1. The tools build, and the encoding is what we think

```
cargo run -p smt-link --bin jog -- 192.168.1.116 x 5
cargo run -p smt-link --bin jog -- 192.168.1.116 y 5
```

Sends nothing. Prints the datagram it *would* send.

- Expected: `DRY RUN — would send "00500x"` and `"00500y"` to `192.168.1.116:1000`.
- Write what you got: `X ______________________  Y ______________________`

### A2. ⭐ Is the gantry board alive? (the cheapest real answer on this sheet)

```
cargo run -p smt-link --bin console -- --ip 192.168.1.116
# in another terminal, twice, ~5 s apart:
curl -s http://127.0.0.1:8080/api/status
```

Send **nothing**. Just watch `frames` and `last_rx` in the JSON.

- `frames` climbing with nothing sent → **the gantry board is powered, on the network, and
  streaming.** Board side is alive.
- `frames` stuck at 0 → the fault is upstream of every servo question: cabling, IP, or a
  board that is not running. Stop here and fix that first.
- Write it: `frames at t=0 ______   at t=5s ______   last_rx ______`

### A3. The board accepts the home command (still disarmed, still sends nothing)

```
curl -s -X POST 'http://127.0.0.1:8080/api/sequence?name=xy_home&confirm=1'
```

- Expected: `DRY RUN — … would send 1 datagram: <payload> · nothing was sent.`
- Write the payload: `______________________`

### A4. ⚠ Armed, one axis at a time, couplings **open**

Arm in the browser at `http://127.0.0.1:8080` — it requires the at-the-machine
acknowledgement, which is the point. Then, separately:

```
cargo run -p smt-link --bin jog -- 192.168.1.116 x 5 --send
cargo run -p smt-link --bin jog -- 192.168.1.116 y 5 --send
```

⚠ **The observable is the drive's display, not this program's output.** Watch each drive
face while the command goes out, and write what the face showed:

| | drive display before | during | after |
|---|---|---|---|
| `X` | | | |
| `Y` upper | | | |
| `Y` lower | | | |

What it rules in or out:

- `X` face stays on `Er-4` and never shows a speed → **the drive is latched and ignoring
  pulses.** That is drive-side, and it is what §3f already predicts. It does **not** mean
  the board failed to send.
- `Y` faces show a speed → the board is emitting `Y` pulses and both drives are acting on
  them. Board side is exonerated for `Y`.
- Neither face reacts at all, while A2 showed frames climbing → the board streams but is
  not pulsing. That would be the first board-side finding on this machine.

---

## Part B — what actually checks a servo (meter and drive face)

Four levels. **Stop at the first failure** — a later level cannot be trusted once an
earlier one fails. Run all three motors at every level and **compare them against each
other**: with three nominally identical units, the healthy ones are the reference, and a
comparison is worth more than any absolute number this sheet could print.

### B0 — power **off**, couplings open

**By hand.** Turn each motor shaft.

- Expected: smooth, with light even cogging. No grinding, no rough spot, no dead zone, no
  scraping.
- `X ____________  Y1 ____________  Y2 ____________`

**Windings, with a multimeter on ohms.** Between the motor's own `U`–`V`, `V`–`W`,
`W`–`U`, at the **motor** connector with the drive disconnected:

| | U–V | V–W | W–U | any phase → motor case |
|---|---|---|---|---|
| `X` | | | | |
| `Y1` | | | | |
| `Y2` | | | | |

- The three phase readings on one motor must be **equal within a few percent**. Unequal, or
  one open, means a damaged winding.
- Every phase → case must read **open** (megohms). Any continuity to the case is an
  insulation failure, and that motor does not go back on the machine.
- ✅ This is the one test that tells you a motor is dead or alive, and it costs five
  minutes and a meter.

### B1 — power **on**, drive **not** enabled

- Does the face show an alarm? `X ________  Y1 ________  Y2 ________`
- Turn the shaft by hand and watch the face. If a position or speed value **tracks your
  hand**, the four-wire serial encoder link is alive end to end.
  `X ________  Y1 ________  Y2 ________`
- ⚠ Some drives blank the monitor until enabled. If nothing shows, that is inconclusive,
  not a failure — write "no reading" rather than "fail".

### B2 — ⭐ enable the drive, send **no** command

This is the single most decisive test on the sheet.

A healthy servo, enabled and uncommanded, **holds position rigidly.** The shaft becomes
stiff and you cannot turn it by hand.

| result | meaning |
|---|---|
| shaft goes **rigid** | ✅ power stage, phase order and commutation all agree. That servo is electrically sound. |
| **buzzes / vibrates / hums** | ⚠ commutation or tuning. See the note below. |
| **drifts or runs away** | ⛔ phase order or encoder polarity wrong — the positive-feedback case. |
| **alarms immediately** | ⛔ read the code; this is where `X` is expected to land. |

`X ________  Y1 ________  Y2 ________`

### B3 — a small command, couplings still open

Jog 5 mm (A4 above) and watch: smooth? the right direction? does it stop cleanly, or hunt
around the endpoint?

`X ________  Y1 ________  Y2 ________`

---

## ⚠ If everything passes and it still runs badly, it is **tuning**, not a fault

Worth separating, because the two need opposite responses and this machine has a history of
the second being mistaken for the first.

| symptom | this is |
|---|---|
| alarm, no motion, wrong direction, position lost | a **fault** — Part B finds it |
| noise, whine, buzz, vibration, roughness at low speed, hunting at the endpoint | **tuning** — gain too high for the mechanism, or a mechanical resonance |

The owner's own history of these motors (`HARDWARE-FINDINGS.md` §3c) is *"they were
healthy, but their precision was low"* and they *"made an unpleasant noise"*. That is the
second row, not the first. A drive whose gain or rigidity setting is too high for a
belt-and-ball-screw axis buzzes and hunts; the cure is the drive's gain / rigidity
parameter or its auto-tune, not rewiring.

⚠ And §3f's wider finding stands regardless: the servo was never where the precision
problem lived. The host commands `100 pulses/mm` — a **10 µm step** — while the encoder is
serial and therefore far finer, and `FIRMWARE-FINDINGS` Finding 3 has every pulse edge made
by a software toggle inside a timer ISR. Tuning a drive will not move either of those.

---

## ✓✓✓ `Er-4` is read, from the manual the owner supplied (2026-09-20)

`Er-4` = alarm `4` = `位置超差` (**position excess deviation** — a following-error fault: the
position-deviation counter exceeded its threshold). Page 85/87 of the `PS100` manual, and
`HARDWARE-FINDINGS.md` §3f has the full citation. The manual's own troubleshooting row for
*"power and pulses applied, motor does not turn or reverses"* — this machine's own symptom,
word for word — names two causes: the encoder zero point has drifted (re-adjust it), or an
encoder fault (replace the motor).

**New step, sharper than a generic reset.** Before clearing the alarm, go to the panel menu
and read **`PA1`** (型号代码, model code — the drive auto-identifies the motor from its
encoder link). Compare it against `60-01330` (the manual's table 7-1 entry whose numeric tail
matches this motor's `60E7L-M01330`) and against the same reading on both healthy `Y` drives.
A mismatch, or a code the drive does not recognise, points straight at the encoder link and
matches alarm `40`/`41` (unsupported / mismatched motor model) rather than a gain or
mechanical cause.

✓✓ **How to actually clear it, found (2026-09-20).** “报警清除” (alarm clear) is a
wired input — **`DI2`, `CN1` pin `4`, labelled `AIRS`** — not a front-panel menu item, and
that is why Chapter 6 has none. ⚠⚠ But each `X`/`Y1`/`Y2` header on the gantry board carries
only **four conductors**, and a `PULS+`/`PULS−`/`SIGN+`/`SIGN−` motion link already needs all
four — so this software's board almost certainly has **no path to `AIRS` at all**. Clearing
`Er-4` is therefore most likely done **at the drive**: a physical button wired to `AIRS`/`SON`
if the cabinet has one, or a power cycle (several alarm-table rows are evaluated fresh at
power-on). Confirm which, in person, before assuming either works.

## ⚠⚠ No documented colour code exists for the `U`/`V`/`W`/`PE` power leads

This matters the moment a motor cable is re-terminated (§3d/§3f: the drive-end wires were
cut). `CN2`'s pins are named in the drive manual (`SD+`/`SD−`/`VCC`/`GND`) — the main-circuit
terminals are **not**: the manual names only `U`/`V`/`W`/`PE`, and colour-to-phase is whatever
the **motor's own** cable/tag says, which this project has never had for `60E7L-M01330`'s
power leads.

**The one thing a meter settles unambiguously, power off:** measure resistance between every
pair of the loose wires. The three that read low and roughly equal to each other are the motor
phases; the one that reads open to those three and shows continuity to the motor's metal
housing is `PE`. Connect `PE` first — it is safe regardless of the other three.

⚠⚠ **Which of the remaining three is specifically `U`, `V` or `W` is not something a meter can
tell you, and guessing under a moving command is not safe.** The manual's own alarm-1 table
lists *"motor `UVW` leads wired wrong"* as its own cause, separate from an encoder zero-point
error — the wrong permutation is not only a direction question, it can leave the motor weak,
buzzing, or unstable. Find the right one with **B2 above and only B2**: enable with no motion
command, watch the shaft. Rigid hold → correct. Buzz → wrong permutation, power off and try
another pairing. Drift or runaway → disable immediately. Never trialled under an actual jog.

## ✓✓✓ Superseded in part (2026-09-20): the `X` drive alarms with `CN1` disconnected

The owner tested it: with the command cable **unplugged**, the `X` drive still raises `Er-4`.
That is the alarm-4 table's *first* row — *接通控制电源时出现* (occurs when control power is
applied), cause **电路板故障** (circuit-board fault), remedy **换伺服驱动器** (replace the
drive). `HARDWARE-FINDINGS.md` §3f has the full record.

⚠ **So most of Part B below is no longer the leading hypothesis for `X`.** The encoder reseat,
the `PA1` comparison and the `U`/`V`/`W` permutation hunt were all downstream of "something
external is upsetting this drive". Nothing external is attached.

**What is still worth running on `X`:** the one free confirming test — put a **known-good `Y`
motor and encoder** on the `X` drive, leave `CN1` off, power up. Still `Er-4` → the drive is
certainly the fault and a replacement `PS100-40` is the fix.

**Part B keeps its value for the other two axes** and for any drive that is replaced: B0's
winding check and B2's enable-with-no-command test are how a newly wired motor is proved
before it is trusted.

## Still outstanding, and blocking

1. **The `X` alarm reset outcome.** Read `PA1` first (above). Re-seat the `X` encoder
   connector at both ends (confirmed 4-pin: `SD+` `SD−` `VCC` `GND` — a half-seated contact
   on that differential pair is the commonest cause of an encoder alarm). Clear the alarm via
   its wired input, **then** command home, and record which happened: returns immediately
   with no command / returns only on the command / does not return.
2. **The `Y` hand-turn test** (`SAFETY-RESIDUALS.md`, 2026-09-19). Per side, from one fixed
   standpoint: which way must each screw turn to move that side toward home, and which way
   does its free motor turn under command. Agreement per side = correct. ✓ If a direction
   needs correcting, the documented fix is parameter **`PA15`** (指令脉冲方向取反, *command
   pulse direction invert*) — never a wire.

---

## ⚠ Safety, unchanged

`SafetyResidual::AS_BUILT`: **single-channel** safety wiring, **no external device
monitoring**, **no guard interlock**, and an **E-stop that needs a person**. Nothing stops
this machine automatically except software that may itself have failed.

- Both `Y` couplings stay **open** until the direction check agrees per side. Nothing on
  this machine detects racking — no sensor, no software check.
- The **first home commanded after re-coupling** is done with a hand on the E-stop.
  `NoControllerSideTravelLimit` means nothing stops a gantry homing away from its sensor.
- `--send` and the armed console move a real gantry. The arm gate requires the
  at-the-machine acknowledgement for exactly this reason.

---

## ⭐ Tomorrow (2026-09-21): the test that decides the drive purchase

The Delta `-F` exchange was refused (owner, 2026-09-20), so the machine stays on `PS100`
**if the `PS100` drives are sound**. `HARDWARE-FINDINGS.md` §7 records the fork; this is the
bench procedure that closes it.

⚠⚠ **`X` is not part of this test.** §3f already proved that drive faulty — it alarms with
`CN1` disconnected. Including it guarantees a failure that means nothing, and a failure that
means nothing is how three drives get bought to replace one.

**Run `B0` → `B1` → `B2` on `Y1` and `Y2` only.** Couplings open throughout.

| both `Y` drives at `B2` | action |
|---|---|
| hold **rigid** | ✓ family sound, one dead unit → buy **one** `PS100-40` |
| **buzz / drift / alarm** | ⛔ → three `ASD-A2-0421-L` |

⚠ **Before converting a bad `B2` into a purchase:** read the alarm code off the panel, and try
`PA15` (指令脉冲方向取反). §3f recorded the two `Y` drives reporting opposite rotation
(`r 190` / `r -190`) — a **direction** problem has a parameter, not a price.

### ⚠ Two things to settle from the manual *before* the bench, not during

1. **The `DI` common pin.** `B2` means asserting `SON` (`DI1`, `CN1` pin 20) with `CN1`
   otherwise unwired. That needs the input common, and **this project has not recorded which
   pin it is** — §4.4 has it. ⚠ Do not guess a common pin on a live drive.
2. ⚠ **`CCWL` (pin 19) and `CWL` (pin 3) are drive-inhibit inputs.** Unwired, they may read as
   *travel limit tripped* and the drive will refuse to enable — which looks exactly like a
   fault and is not one. Check in §4.4 whether they are active-low, and whether a parameter
   disables them, before deciding `B2` failed.

### ✓ Worth doing the same afternoon, while the drives are on the bench

- **Read `PA1`** on `Y1` and `Y2` and compare against `60-01330` (§7.1 table 7-1). A
  disagreement between the two, or an unrecognised code, is direct evidence about the encoder
  link.
- **The ohmmeter check** across the old gantry board's `Y 軴 1` and `Y 軴 2` pads, board
  unpowered. Continuous = the vendor fed two `PS100` inputs from one net for years, which
  answers the `ZMC` fan-out question empirically.
- **Measure the board's pulse output voltage** — 5 V or 24 V. ⚠ `PULS±`/`SIGN±` are damaged
  above 5 V (§4.4.3), so this is needed before anything is wired to anything.

## ⚠ Safety, unchanged by any of the above

Single-channel wiring, no external device monitoring, no guard interlock, and an E-stop that
**needs a person** — nothing stops this machine automatically. Couplings stay open for every
test on this sheet, so a runaway turns a shaft and not a gantry.
