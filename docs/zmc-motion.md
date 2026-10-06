# Motion on the `ZMC304X-1` — the host side

The owner's 2026-09-26 decision moved **X / Y1 / Y2** off the vendor gantry board and onto the
`ZMC304X-1` (`docs/HARDWARE-FINDINGS.md` §11, §12). This page is the host software that
followed: what exists, what it refuses, and the exact order in which the open questions have to
be answered before anything moves.

Code: `smt-link/src/zmc/` (`zbasic`, `scale`, `sim`, `gantry`), `smt-link/src/stop.rs`,
`smt-supervisor/src/throughput.rs`, `smt-app/src/zmc_run.rs`.

## The shape

| layer | what it is | hardware needed |
|---|---|---|
| `zmc::zbasic` | typed commands → the ZBasic strings a console sends, and the `ZmcConsole` trait | none |
| `zmc::scale` | mm ↔ command pulses, and the Delta `P1-44`/`P1-45` gear behind the ratio | none |
| `zmc::sim` | a four-axis `ZMC` in memory, with trapezoidal move timing and a transcript | none |
| `zmc::gantry` | X with Y1/Y2 as a commanded pair: configure, home, move, stop | none to dry-run |
| `stop` | one stop fanned out to three controllers over three links | none to test |

Everything above runs in CI with no hardware. That is deliberate and it is the same pattern
`transport::ByteTransport` already uses for the serial port.

## Why the FFI binding lives in a crate of its own

> ✓✓ **2026-10-05, later: the header arrived and the binding is written.** This section
> used to be headed *"Why there is no FFI binding in this repository"*, and it was right
> for as long as it stood: the first `zmotion.dll` the owner sent was 32-bit and carried
> no type information at all (232 exports, zero mangled, zero `@N`, no `.pdb`), so under
> §14 — *"the headers, or nothing"* — nothing could be written. The owner then supplied
> **`zmotion.h` itself** and a **64-bit `zmotion.dll` (`4.8.6.64`)**, which is the "or the
> headers" half of that rule. The binding is `smt-zmc-ffi`, it is the only crate here that
> may contain `unsafe`, and `docs/zmc-ffi.md` carries each declaration with its header line
> number. `docs/zmotion-dll-findings.md` keeps both readings side by side.
>
> ⚠ The crate adds a way to *send* motion and no way to make it safer. `smt zmc-probe`
> sends **only queries**; no live-motion subcommand exists, because `LivePermit`'s
> preconditions — a measured pulses/mm, a confirmed axis map, Y gears proven identical, a
> named operator's acknowledgement — are unmet, so one would refuse on every run today.

The documented path to a `ZMC` is `libzmotion.so` / `zmotion.dll` and `ZMC_DirectCommand`,
which takes a ZBasic command string over the network and returns the reply. A local session has
already read this controller that way: firmware `4.4000`, `ATYPE` `7 7 7 7`, `UNITS 1`,
`AXISSTATUS 0`, `AXIS_ENABLE 1`, soft limits `±200,000,000`
(`docs/MOTION-CONTROLLER-SELECTION.md` §14).

That same document sets the rule this module keeps:

> ⚠⚠ **Do not reconstruct signatures from `nm`. The headers, or nothing.**

A C symbol carries no type information. Guessing an out-parameter on the library that commands
three servo drives is exactly the class of mistake this project refuses elsewhere. So
`ZmcConsole` is a trait with **one** method, and the real backend is a dozen-line impl written
against `zmotion.h` / `zmcaux.h` **on the target host**:

```rust
impl ZmcConsole for ZmotionConsole {
    fn execute(&mut self, c: &ZmcCommand) -> Result<String, ZmcConsoleError> {
        // ZMC_DirectCommand(self.handle, c.render(), &mut buf, buf.len())
    }
    fn settle(&mut self) { std::thread::sleep(Duration::from_millis(1)); }
}
```

Nothing else in this crate changes when it arrives.

## ✓ The grammar, checked — 2026-10-05

This module was written against the `ZMC` **hardware** manual's examples, with the ZBasic
**software** manual not in hand. On 2026-10-05 the owner sent a *ZBasic* manual, which turned
out to be the wrong one — **Zedcor ZBasic, a 1987 BASIC compiler for MS-DOS, Apple II,
Macintosh, CP/M and the TRS-80.** A name collision, nothing to do with motion control: searched
for every verb this project uses, it contains none of them. It is not in the repository.

The four readings that mattered were then checked against **Zmotion's own published
documentation**, and all four held:

| reading | status |
|---|---|
| `ATYPE = 7` is a pulse+direction axis | ✓ **and more** — see below |
| `CANCEL(2)` / `RAPIDSTOP(2)` stop current **and** buffered motion | ✓ both verbs share four modes; `CANCEL` is per-axis, `RAPIDSTOP` applies to every axis |
| `IDLE` is non-zero when motion has ended | ✓ `0` while moving, `-1` when done |
| `DATUM(mode)` homes **one** axis, so a gantry needs one call per axis | ✓ and it zeroes that axis's `DPOS` |

### ✓✓ `ATYPE = 7` now has a meaning, and it is a better one than the gloss

| value | meaning |
|---|---|
| `0` | virtual axis — emits nothing |
| `1` | pulse + direction, **no** feedback |
| `2` | analogue-voltage servo |
| `3` | quadrature encoder input |
| `4` | pulse + direction out, **with quadrature encoder** feedback |
| `5` | pulse + direction out, with pulse/direction encoder feedback |
| `6` | pulse/direction-method encoder input |
| **`7`** | **pulse + direction out, with the `EZ` (Z-phase index) input** |

`docs/HARDWARE-FINDINGS.md` §15.6 recorded `7` as *"reported as read, not as understood"*, and
warned that an `ATYPE` selecting quadrature instead of pulse+direction would move a motor in a
way nobody predicted. **It does not.** `7` is pulse+direction, correct for a Delta in `PT` mode
(`P1-01 = 0`, `P1-00 = 2`), and it carries something the gloss missed: the `EZ` index input.

✓✓ That also closes **§15.7's conditional**. Z-signal homing needs `ATYPE` `4` or `7`, and
Zmotion names the switch-then-index modes (`5` forward, `6` reverse) as the precise ones and
recommends them. **This machine's as-found axis type is the one that permits them** — the
index-pulse homing §15.7 hoped for is available, not hypothetical.

`AxisType`, `DatumMode` and `StopMode` are typed in `zmc::zbasic`, so `7` is a named variant
rather than a number, and `Gantry::configure` **reads** `ATYPE` and refuses an axis that is not
a pulse type. It never writes it: `ATYPE` is how the machine is wired, not a preference, and
overwriting a correct value with an assumed one is the fabricated calibration `CLAUDE.md`
forbids.

### ⚠ Provenance, stated precisely

The table above came from Zmotion's published documentation reached **through search**, not from
a manual PDF anyone here can open — this environment's network policy denies
`zmotion.com.cn`, `cnblogs.com` and `gongkong.com`, so nothing was quoted from a file in the
repository. That is better than a gloss and weaker than a citation.

`ZmcCommand::render` therefore stays public and total, and `smt zmc-dry-run` prints the whole
transcript. **Diff it against `ZDevelop`'s own terminal before a controller sees it.** That is
not a formality — it is the only thing standing between a second-hand grammar and a servo.

### ✓ And two parameters this project did not have

`CREEP` is the crawl speed the axis lands on its zero point at — `SPEED` finds the datum switch
quickly, `CREEP` finishes the job. `Gantry::configure` writes it whenever homing is configured;
left at `0`, a home never crawls.

`FWD_IN` / `REV_IN` / `DATUM_IN` map the travel-limit and datum switches to controller inputs.
⚠⚠ **This is the "something must act on them" of §11.5** — it is the only thing that makes the
`ZMC` enforce a limit from a switch at all. `LimitInputs::NotWired` is the machine today, and
`configure` then writes **no** input rather than pointing one at an input that carries nothing:
a limit that looks configured and enforces nothing is worse than an unset one.

Two homing refusals follow from the pair, both checked **before** the first `DATUM`:

- `HomingNeedsIndexInput` — the mode reads the `Z` signal and the axis's `ATYPE` cannot see one.
- `HomingNeedsDatumSwitch` — ⚠⚠ the dangerous one. A switch-then-index home with no switch
  wired runs the axis at full `SPEED` toward the end of its travel, and
  `NoControllerSideTravelLimit` holds at both ends of this machine's chain.

## `smt zmc-dry-run`

```
cargo run -p smt-app --bin smt -- --config smt.example.toml zmc-dry-run
cargo run -p smt-app --bin smt -- --config smt.toml zmc-dry-run --speed-mm-s 600 --datum-mode 3 --json
```

It builds the real plan from the real job file and executes every X/Y move against the
simulated controller through the same `Gantry` a live run would use. On the repository's own
fixture, today:

```
ZMC GANTRY DRY RUN (simulated controller — nothing moved)
  2025 of 2160 X/Y moves accepted, 18243 commands (6081 motive)
  scale: 100 pulses/mm — 100 pulses/mm is the old drives' gear, and those drives are not
         fitted; it has never been checked against a rule on this machine
  commanded motion: 460.382 s
  throughput: 2815 components/hour over 460.382 s (360 placed of 360 attempted)
              — predicted from commanded motion only — an upper bound, not a rate
  ⚠ racking: NOT FITTED — no encoder reaches the controller, so Y1 cannot be compared
             against Y2; racking is undetected, not absent
  LIVE MOTION REFUSED (4 precondition(s))
```

Three things in that output are worth reading twice.

**`2815 components/hour` is a prediction and says so.** `smt_supervisor::throughput` carries
the basis inside the type, so a predicted figure cannot be quoted as a measured one by being
copied into a different sentence. **IPC-9850** — the standard placement rates are quoted
against — counts components per hour over *all* elapsed time, stoppages included; a figure from
commanded motion alone has no feeder wait, no vision retry and no board handover in it. It is
an upper bound on a perfect run, useful for comparing two plans and for nothing else. The
measured figure folds the evidence archive, and on this machine it is correctly unavailable,
because nothing has been placed under this software.

**`135 of 2160` moves were refused**, every one of them a target with **positive X** against a
migrated envelope of `-660 … 0` mm. That is a real finding from running this, not a bug in it:
either the legacy soft-limit signs or the job fixture's coordinate convention is not what this
project thinks it is. It is the same shape of question as the pulse scale and it is answered
the same way — on the machine, not in the code.

**`460.382 s` is at the configured `--speed-mm-s`, not at the machine's capability.** The
ceiling is whichever binds first: the drive, the pulse port, or the mechanics. Only the pulse
port is checkable from here, and `MoveProfile::fits_pulse_rate` checks it.

## The order the open questions have to be answered in

Each of the first three is a `LiveRefusal`, so the software will not run live until it is
answered. The order is not arbitrary — each step is safe only because the one above it is done.

1. ~~**`ATYPE = 7` against the code table.**~~ ✓ **Closed 2026-10-05**, above: `7` is
   pulse+direction with the `EZ` index input, which is correct for a `PT`-mode Delta and is
   what the precise homing modes need. ⚠ The provenance is Zmotion's published documentation
   via search, not a manual in the repository, so the transcript diff against `ZDevelop`
   remains the check before the first live command.
2. **Which axis is which** — couplings open, drives unpowered, turn each shaft by hand and read
   `MPOS`. ⚠ `AXIS_ENABLE` read `1` on all four axes, so **drop the enable or drop drive power
   first**, or the shafts are held and cannot be turned.
   → fills `AxisMapProvenance::ConfirmedByHandTurn`.
3. **The pulse scale, with a rule.** Command a known number of pulses, measure the travel.
   ⚠⚠ The factory gear `128`/`10` is 100,000 command pulses per motor revolution, which at a
   10 mm lead is 10,000 pulses/mm — **a factor of 100 from the migrated `100`**. One of the belt
   ratio, the gear, or the migrated figure is wrong, and only the rule says which.
   → fills `ScaleSource::MeasuredWithRule`.
   ⚠⚠ Then set `P1-44`/`P1-45` **byte-identical on `Y1` and `Y2`**. Nothing detects racking.
4. **Real soft limits**, from the measured scale: `Gantry::configure` writes them over the
   `±200,000,000` the controller was found holding.
5. **The limit and datum switches into the `ZMC`'s inputs**, then `FWD_IN` / `REV_IN` /
   `DATUM_IN` set to those inputs. ⚠⚠ Until this is done the controller enforces no switch
   limit, the drive enforces none either (`P2-15`/`P2-16`/`P2-17` are `0`), and the soft limits
   written in step 4 are the only thing in the path — a number compared against the
   controller's own `DPOS`, which does not survive a lost step or a wrong scale.
6. **A `DATUM` mode and a `CREEP` speed**, which is what `Gantry::home` needs. ✓ Mode `6`
   (switch-then-index, reverse) is the one this machine's `-660` / `-430` envelope and its
   `ATYPE = 7` both point at — but it needs a datum switch from step 5, and `home` refuses
   without one. ⚠ Homing, the homing speeds and the **initial stop position** are this
   project's problem now: the vendor's `ok`-handshake parameter push
   (`docs/udp-protocol.md` §10.37) went to the board that no longer moves the gantry, and its
   absence is the owner's original report — *the gantry used to stop at the beginning and now
   does not*.
7. **Only then**, in the order `MOTION-CONTROLLER-SELECTION.md` §14 gives: `axis3` first
   (nothing attached), then a real axis with drive power **off** and an instrument on pins
   23/11, then one axis powered with the coupling **open**, then `Y` with both couplings still
   open and the 1:1 follow proven by turn count.

## ⚠⚠ Safety

Restated because this is a motion path, per `CLAUDE.md`'s non-negotiable:

- Single-channel safety wiring, no external device monitoring, no guard interlock, and **the
  E-stop needs a person**. Nothing stops this machine automatically except software that may
  itself have failed.
- **Racking is undetected today**, on every topology described in this repository.
- **No hardware travel limit is wired at either end of the chain** — not on the drive
  (`P2-15`/`P2-16`/`P2-17` are `0`) and not on the `ZMC` (its 24 inputs read nothing yet, and
  `FWD_IN`/`REV_IN` read `-1`, "no input assigned"). `configure` writes them the moment they
  are wired and declared; it cannot wire them.
- A stop must reach **three** controllers over three links, and only the E-stop reaches all
  three. `smt_link::stop` models a partial stop as a first-class outcome; it cannot deliver one
  to a controller it cannot reach.
- `AXIS_ENABLE` read `1` on all four axes. If `DB26` pin 3 is wired to the drives' `SON`, the
  drives are energised now.

See `docs/SAFETY-RESIDUALS.md` 2026-10-05 for what this code enforces and what it only
describes.
