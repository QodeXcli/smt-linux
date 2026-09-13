# Operating this machine without a terminal

One command, once. After that the console is running whenever the machine is on, and the
desktop icon opens it.

```bash
cd ~/smt-linux && ./scripts/install-console.sh
```

That builds the console, installs a **user** systemd service so it starts at login, and
puts a "SMT machine console" icon in the applications menu. Nothing is installed
system-wide, nothing needs `sudo`, and `./scripts/install-console.sh --uninstall` removes
exactly what it added.

Then open **http://127.0.0.1:8080** — from the icon, or a bookmark.

## The one thing that is deliberately not automatic

**The console starts disarmed, every time, and the service file has no way to arm it.**

Disarmed, every button is a dry run: it reports the datagram it would send and sends
nothing. Arming happens in the browser and requires ticking

> I am at the machine right now, the envelope is clear, and my hand is on the E-stop.

That is not ceremony. A `--arm` flag typed once at startup keeps granting permission hours
later, to whoever opens the page, for a gantry moving in a room the flag knows nothing
about. A person confirming presence is the only thing that can actually make that promise,
so it is the only thing allowed to.

⚠ Arming survives until you disarm or the service restarts. It does not expire. If you walk
away from an armed console, disarm it first.

## What each panel is for

| panel | what it does |
|---|---|
| **STOP** | Sends `101n` / `102n` to the gantry, then **`106r` to both boards**. ⚠ This row said "gantry only, no head-board stop is known" until 2026-09-13; that became false and is corrected under the rule in `docs/SAFETY-RESIDUALS.md`, recorded there first. ⚠ `106r` is *inferred* from the vendor's limit handler, not captured, and every step is attempted even if one fails. The E-stop is still the only thing that cuts motor power whether or not a controller is listening. |
| **Limit** | The board reports `x+`/`x-`/`y+`/`y-` when a hardware limit trips. ⚠ Reporting is not enforcing — the *host* is what stops, so `NoControllerSideTravelLimit` stands. |
| **Arm** | The gate above. The whole page gets a red outline while armed. |
| **Gantry jog** | X/Y by the selected step. Home returns to the tracked origin. |
| **Gantry speed** | Sends `10<percent>f` — the vendor's own `速度调节` box. ⚠ This console never sent it before 2026-09-12, so the board had been moving at whatever the vendor software last set, which is the likeliest reason jogs crawl. It is a speed for motion with no controller-side travel limit behind it: start low. |
| **Gantry top speed** | Sends `71<v>S` / `72<v>S` — line 4 of the configuration, `高速度`. This is the number `10<percent>f` is a percentage **of**, and this machine's file holds 50 against a homing speed of 900. ⚠ Unit unknown, no clamp anywhere, band→meaning read from line order and only *probable*. Raise it in steps and watch the machine. |
| **Signal log** | Counts every inbound word since you pressed Clear. Sends nothing, so it works disarmed. This is how the four board sensors and the vacuum switch get mapped: clear, block one sensor by hand, read which counter moved. |
| **Position** | What the **board** reports. It streams its own position continuously, at rest as well as in motion (~48 Hz), so this is not a count of what the console commanded. If the board has not been heard from, the panel says so rather than showing a zero. |
| **Scale check** | Enter what you commanded and what you measured with a ruler; it reports the implied pulses/mm against the configured one. |
| **Head board** | Disabled, with the reason. Not "grammar unknown" — see below. |
| **Calibration confidence** | Each axis's scale and what kind of evidence stands behind it. |
| **Residuals** | The standing safety residuals, live from `SafetyResidual::AS_BUILT`. |

## Why the head board's buttons are greyed out

Not because the command grammar is unknown — it was recovered in full from the vendor's own
IL (`docs/udp-protocol.md` §10.6). Two other reasons:

1. **There is no single Z or R axis.** Twelve lifts and twelve rotations, one per nozzle.
2. **The wire value is motor steps**, and the lift's pulses-per-millimetre is *read* from
   the machine's configuration and has never been measured. The X scale is confirmed
   against a live capture and the rotation is at least self-consistent; the lift has
   neither.

A guessed lift scale is not a wrong number — it is the nozzle driven into the board. The
scale check panel is how that gets closed, one axis at a time.

## The first useful thing to do

1. **Before arming**, read the position panel. The board streams it continuously, so you
   can see where the gantry is and which direction has room *without moving anything*. On a
   machine whose controllers enforce no travel limit, that matters more than it sounds.
2. Arm, and jog X by a small amount. Watch the position change: that is the whole
   host → board → motion path, proven in one move.
3. Mark a reference on the gantry, jog a known distance, measure it with a ruler, and put
   both numbers into the scale check.

Step 3 is the one that matters. The telemetry agreeing only proves the board is
self-consistent with itself; **the ruler is what turns a read number into a measured one.**

⚠ Throughout: the E-stop is fitted and works — it cuts the motor power path and the
controller stays locked out until released. This console can neither see it nor trigger it.
It is single-channel, with no external device monitoring and no guard interlock, and it
**needs a person's hand**. Neither controller enforces a travel limit either, so the only
check on a wrong number is the one in this software.
