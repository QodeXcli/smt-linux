# Hardware findings from machine inspection (2026-09-06)

Recorded from photographs of the opened machine. **Each item is tagged with how well it
is established**, because several of these overturn assumptions the code was built on and
the difference between "seen" and "inferred" decides how much rework is justified.

- **CONFIRMED** — legible in a photograph.
- **REPORTED** — the owner's observation at the machine; not visible in the photos alone.
- **INFERRED** — reasoning from the evidence; must be checked before code depends on it.

---

> **Update — several open questions below are now answered by the firmware.** The owner
> disassembled the controller image; see [FIRMWARE-FINDINGS.md](FIRMWARE-FINDINGS.md).
> In short: the host link is **UDP/Ethernet, not serial** (§1 "Ethernet actually used?"
> → yes); the controller reads **no vacuum ADC** (§2's shared-vs-per-head question is
> moot — there is no channel); `Z1..Z12` are **select** lines over six shared pulse
> channels (§1's open question → option 2); limit inputs are **Active-LOW** at the pin;
> and **no encoder returns to the MCU** (§3's racking detection cannot be done at the
> controller). The findings below are kept as recorded; where they conflict, the
> firmware document is the later and stronger source.

## 1. Control board — STM32F407ZET6

| Item | Status | Detail |
|---|---|---|
| MCU | CONFIRMED | `STM32F407ZET6`, LQFP144. The 144-pin package is consistent with per-head signals. |
| RJ45 jack | CONFIRMED | Present, with integrated magnetics. |
| Ethernet actually used? | **OPEN** | A populated jack does **not** prove the host link was Ethernet. The legacy report documents RS-232 @115200. Must be verified — see §5. |
| `Z1..Z12` connectors | CONFIRMED | Left side, with 74HC245-class buffers. |
| `吸气电磁阀` (suction solenoids) | CONFIRMED | Header, 12 positions. |
| `吹气电磁阀` (blow solenoids) | CONFIRMED | Separate header, 12 positions. |
| `贴头限位检测` (head limit/home) | CONFIRMED | 12 sensor inputs plus 5V/GND. |
| 24V solenoid drivers | INFERRED | Darlington array (ULN2803-class) on the right, switching the 24V valve coils. |
| **Nozzle stepper drivers are EXTERNAL** | INFERRED (strong) | Only small SOIC logic buffers on the left; **no heatsinks, no power packages, no large FETs** anywhere. A real stepper power stage cannot be dissipation-free. The board buffers logic-level STEP/DIR out through `Z1..Z12` to external driver modules. **To confirm: trace where the `Z1..Z12` cables terminate.** |

### Open question — what do the `Z1..Z12` lines actually carry?

Twelve nozzles needing STEP **and** DIR would be 24 signals, but the connector appears to
carry `Z1..Z12` plus power. So one of these must be true, and they imply very different
firmware:

1. `Z1..Z12` are **STEP** lines with a **shared DIR** (workable if only one nozzle moves
   at a time, or all move together);
2. `Z1..Z12` are **enable/select** lines and a shared STEP/DIR bus drives the selected
   nozzle;
3. DIR is carried on a second connector not yet identified.

**Do not model the per-head Z axis until this is settled** — each option changes the
control loop.

## 2. Pneumatics

| Item | Status | Detail |
|---|---|---|
| Valve model | CONFIRMED | `HIGHEND H103-DM`, `DC24V 1.2W`, **`3/2 NC`**, `P 0~7bar`, `100%ED`. (`CLAUDE.md` writes it `H1O3-DM`; the label reads `H103-DM`.) |
| Bank photographed | CONFIRMED | 8 valves on an aluminium manifold, 8 clear silicone tubes to the nozzles, blue manual overrides. |
| One valve pair per head | INFERRED | The board carries **separate** `吸气` and `吹气` headers of 12. The photographed bank of 8 is therefore likely the **vacuum** bank, with a second blow bank elsewhere. **To confirm: locate the second manifold.** |

### ⚠ This breaks the contract's valve model

`smt_contract::pneumatic::ValveBank` models exactly **two** valves (`VacuumPick`,
`PurgeBlow`) with **global** mutual exclusion. The real machine has up to 12 vacuum and 12
blow valves — **one pair per head** — so mutual exclusion is a **per-head** invariant, not
a machine-wide one. Two heads may legitimately be in opposite states at the same instant.
The current type would either forbid legal states or fail to forbid illegal ones.

## 3. Gantry servos

| Item | Status | Detail |
|---|---|---|
| Model | CONFIRMED | `60E7L-M01330`, Haijie Jiachuang. `Tn 1.27 N·m`, `Pn 0.4 kW`, `Un 220V`, `In 2.6A`, 60 mm flange. |
| Closed loop | CONFIRMED | An encoder connector is present on the motor body. |
| Drive coupling | ⚠ **CORRECTED 2026-09-18** | **Ball screw, not a belt drive.** The row used to read "timing-belt pulley on the shaft" and stopped there, which was half the chain and led to the wrong half. See below. |
| Full drive train | CONFIRMED 2026-09-18 | **motor → timing belt (reduction) → ball screw → linear guide rail.** Photographed: the belt is the motor-to-screw reduction; the *linear* drive is the screw. |
| Home / limit sensor | CONFIRMED 2026-09-18 | A slotted optical interrupter of the OMRON `EE-SX67ₓ` pattern (label reads `EE-SX67?-WR`), mounted on the rail bracket. |
| ⚠ Corrosion | CONFIRMED 2026-09-18 | Heavy rust on the structural member **immediately beside the rail and screw**. See the note below — this is an accuracy problem, not a cosmetic one. |
| Three motors present | CONFIRMED | Owner's observation, and the board silkscreen below names three axes. |
| Assignment X / Y1 / Y2 | **CONFIRMED 2026-09-18** | Photographed board silkscreen: `X 軴`, `Y 軴 1`, `Y 軴 2`, three separate headers. Was INFERRED "standard for a wide gantry"; the guess was right, and it is now read rather than assumed. |
| Y1 and Y2 are separately wired | CONFIRMED | Each of the three has **its own 4-pad header and its own 4-conductor bundle**. They are not one signal fanned out at the board. |
| 4 conductors per axis | CONFIRMED | Blue / white / red into a 3-pad box, plus a fourth pad boxed on its own. Same footprint repeated for all three, and a fourth instance of it left unwired. |
| ~~Step/dir differential line driver~~ | ⚠ **WRONG — corrected 2026-09-18** | It is **single-ended open-collector with a common positive**, not a differential pair. See below. |

#### ⚠ The step/dir interface is open-collector, not a line driver (2026-09-18)

The old drive's own wiring guide (`实物接线图`, vendor listing graphic — the drive **model's**
interface, not a photograph of this installation) gives two options on its 44-pin `CN1`:

```text
5V 控制线              24V 控制线
  5#  5V+               21#  脉冲-   pulse−
  6#  5V+               22#  方向-   direction−
 21#  脉冲-   pulse−     7#  公共端 24V+   common
 22#  方向-  direction−
```

Both are **common-positive, sinking**: the `+` side is tied to the supply and the controller
pulls `pulse−` and `direction−` **low**. So the gantry board's step/dir outputs are
open-collector sinks. Nothing here is differential.

⚠ The old table called it a differential line driver, marked REPORTED/INFERRED with the
reasoning "typical for this class of drive". It was typical, and it was wrong — a category
guess standing in for an observation. It also said the point "affects interface hardware, not
firmware logic", which is true and is exactly why it went unchecked for so long.

⚠ **Which of the two voltages this machine used is NOT established.** Reading it off the
existing control cable settles it: a common wire landing on pins 5 & 6 means the 5 V option,
one landing on pin 7 means 24 V. That answer decides the new drive's wiring and, on a 24 V
input, whether a current-limiting arrangement is required.

### ⚠ The gantry is ball-screw driven — corrected 2026-09-18 (owner)

The owner's words: *"the gantry is not belt-driven, it has a screw attached to it."* The
photographs settle the whole chain:

> **motor → timing belt (reduction) → ball screw → linear guide rail**

⚠ The belt is real, which is why the old row was half-right and therefore misleading: it is
the **reduction between motor and screw**, not the linear drive. Everything this document
reasoned "on a belt gantry" has to be re-checked against a screw, and two conclusions move.

**Speed — the ceiling is lower, and it is mechanical.** A ball screw trades speed for
stiffness. At the motor's rated 3,000 r/min, a 10 mm lead at 1:1 gives **500 mm/s**; a 5 mm
lead gives 250 mm/s; any belt reduction lowers it further.

⚠ That makes the open-collector pulse ceiling even less of a constraint than §6 already
said: at 100 pulses/mm and 500 mm/s the link carries **50 kpps against a 200 kpps limit** —
four times the headroom. **The screw lead and the motor's rated speed are the ceiling on this
machine's placement rate, and no control bus changes either.**

**Precision — better than assumed, which cuts both ways.** A preloaded ball screw has no belt
stretch and no tooth slip, so the mechanics are stiffer and more repeatable than this document
assumed. ⚠ The same fact shrinks what a linear scale can add (see §6).

**The `L` measurement is unchanged.** `L` is now *screw lead × belt reduction*, two unknowns
instead of one — but marking the **motor** shaft, turning it exactly one revolution by hand
and measuring the carriage travel measures the whole chain at once and needs neither factor.

✓ **And it gives a sanity check the belt assumption could not.** Screw leads come in round
numbers, so the resulting gear ratio should be clean:

| screw lead | belt | `P` (pulses/rev) | `P1-44 / P1-45` |
|---|---|---|---|
| 10 mm | 1:1 | 1000 | **1280 / 1** |
| 5 mm | 1:1 | 500 | **2560 / 1** |
| 20 mm | 1:1 | 2000 | **640 / 1** |
| 10 mm | 2:1 | 500 | **2560 / 1** |

If the measured `L` produces an ugly ratio, the measurement is wrong — re-measure before
trusting it.

### ⚠⚠ Rust on the structure beside the rail and screw (2026-09-18)

The same photograph shows heavy corrosion on the structural member **immediately alongside the
linear rail and the ball screw**. The screw's own raceway still looks bright, but the metal
next to it does not.

This is not cosmetic on this machine. Rust migrating onto a rail raceway or into a ball nut
costs exactly the thing this whole project exists to chase: **rail pitting destroys both
positional repeatability and bearing life**, and it does so gradually, so it will look like a
calibration that keeps drifting rather than like a mechanical fault.

**Before commissioning:** clean and re-lubricate the screw and both rails, and inspect the
raceways for pitting under a light. ⚠ A gantry whose rail is pitted will not hold a
calibration no matter how good the drives, the bus or the software are — and it would be
absurd to argue about EtherCAT over a machine that is rusting.

### ⚠ Gantry racking is a mechanical-damage hazard

⚠ **The condition this note was hedged on is now met** (2026-09-18). `Y 軴 1` and `Y 軴 2`
are separate silkscreened headers with separate bundles, so the controller drives two Y
channels. This paragraph used to open "*if* Y1 and Y2 are two independently commanded axes";
they are. The hazard is not hypothetical.

Commanding them to **different** targets twists the gantry. This must become a hard invariant in firmware: Y1 and Y2 step
targets are equal, save for a calibrated squaring offset. Note that **nothing detects
racking**: the E-stop cuts the motors when a person presses it, but no sensor and no
software will notice the gantry twisting.

**Blocking question — mostly answered 2026-09-18.** "Is Y2 slaved to Y1 **inside the servo
drive**, or must the controller emit two synchronised pulse trains?" The board has two
separate Y headers, so it **emits two**. The firmware has two Y axes, not one.

⚠ What a photograph cannot rule out is the two headers being the same net on the board, fanned
out for wiring convenience. **Two minutes with an ohmmeter settles it**: continuity between the
corresponding pads of `Y 軴 1` and `Y 軴 2`, board unpowered. Continuous = one channel;
open = two. Do this before writing any code that assumes two.

## ✓ 3b. Eight heads — the first migrated number checked against the machine (2026-09-18)

A photograph of the head assembly confirms what `smt_contract::head` already models. Counted
directly: **8 valves on the manifold, 8 clear tubes, 8 stepper motors, 8 nozzle tips**. The
head's own PCB is silkscreened **`八头贴`** — `八` is *eight*.

`HeadBank::as_built()` builds `HEAD_POSITIONS` = **8** heads from `xzsj.txt`, and it has been
right all along. ⚠ This matters beyond the number itself: it is **the first migrated value in
this project to be checked against the physical machine and found correct.** Every other
migrated figure — the nozzle offsets, the place heights, `gdsj.txt`'s `156` — is still on the
report's word alone.

⚠ Note the asymmetry it does *not* resolve: the **protocol and the board support twelve**
(`00<steps><A…N>`, twelve rotations, two valve banks of twelve). The **machine is fitted with
eight**. Both are true, and code that confuses "what the wire can address" with "what is
bolted on" will index a nozzle that is not there.

### ⚠ `xzsj.txt`'s head 5 / 7 / 8 state is the vendor's failure, not the hardware

This document asked whether head 5's `NozzleFitment::None` and the mask on heads 7 and 8 meant
missing hardware. **Answered by the owner, 2026-09-18:** the machine has had all eight heads
from the start; *"the factory could not activate them because they did not know how, and could
not use them properly."* The photograph agrees — all eight positions carry a tip.

So three states have to be kept apart, and the file conflates two of them:

| | what it means | where it comes from |
|---|---|---|
| **fitted** | a nozzle is physically on the head | the machine — all **8** |
| `NozzleFitment::None` on head 5 | no nozzle *type* is recorded | `xzsj.txt`, i.e. what the vendor wrote down |
| `masked` on heads 7, 8 | the operator's 吸嘴屏蔽 switch is off | `xzsj.txt`, i.e. a vendor **decision** |

⚠ **Neither of the last two is a hardware limit.** They are the previous software's state,
inherited. This is squarely the case `CLAUDE.md` describes: *"the legacy machine did X is
evidence about the hardware, never a target to match"* — and here the legacy behaviour is a
limitation, so it gets replaced.

**What is deliberately NOT changed in code, and why.** It would be one line to give head 5 a
nozzle id and clear the two mask bits. That line is not written, because:

- ⚠ **Head 5's nozzle *type* is still unknown.** A tip is visible; whether it is a 501, 503 or
  505 is not. Inventing one is exactly the fabricated calibration `head.rs` exists to refuse.
- ⚠ **Clearing a mask puts a head into production picks.** That is an operator action with a
  physical consequence, and it belongs to a commissioning step that can be logged, not to a
  default buried in `as_built()`.

**What to do instead, when the cover is next off:** read the nozzle type off each of the eight
tips and record all eight in `xzsj.txt`. Then the calibration work list becomes all eight
rather than the five `awaiting_calibration()` returns today — and **five of eight heads is a
37% throughput loss this machine has apparently been carrying since it was built.**

## ⚠ 3e. A bigger same-brand motor — torque helps, rpm does not (2026-09-18)

The owner raised a third option: **a 700 W motor from the old motor's brand**, described as
*"twice the speed"*. The attraction is real — the interface is the one the gantry board
already drove, so the 5 V / 24 V question and the level-shifter question both disappear.

⚠ **But "700 W" can mean two opposite things, and they give opposite answers.**

| | torque @ 3000 r/min | what the wire must carry | verdict |
|---|---|---|---|
| old `60E7L-M01330`, 400 W | 1.27 N·m | 50 kpps for 500 mm/s | — |
| **700 W at the same 3000 r/min** | **~2.23 N·m** (+75%) | **unchanged — 50 kpps** | ✅ **real gain** |
| 700 W at 6000 r/min | ~1.11 N·m (−13%) | **100 kpps** for 1000 mm/s | ❌ throttled, and *worse* acceleration |

**Why torque is the one that helps here.** A placement gantry's moves are **short** — feeder to
board is of the order of 100–400 mm. On a move that short the axis may never reach top speed
at all: the whole move is accelerate, then decelerate. So **cycle time is set by acceleration,
which is torque, not by top speed, which is rpm.**

⚠ And more torque at the *same* rpm needs **no more pulses per second at peak** — it simply
reaches the same peak sooner. So it is not throttled by the pulse ceiling, and it is not
throttled by §3c's ISR estimate either.

⚠⚠ **A higher-rpm motor is throttled by both.** At 100 pulses/mm, 1000 mm/s needs 100 kpps,
which §3c estimates the vendor firmware cannot produce. That variant would be paid for and
then capped in software.

> **So the question to put to the supplier is "how much torque at 3000 r/min", not "how fast".**

### ⚠ Two risks that come with it either way

1. **Frame size.** 400 W in this class is a **60 mm** frame; 700–750 W is usually **80 mm** —
   Delta's own table pairs 750 W with `ECMA-C△0807□S`, an 80 mm frame, and the pattern holds
   across the industry. That means **three new mounting plates and three new couplings**, a
   different shaft diameter, and a real chance it does not physically fit the existing
   brackets. ⚠ **Confirm the frame size and shaft diameter before ordering** — this is the
   larger headache of the two options, not the smaller one.
2. ⚠ **The noise comes back.** The complaint that started the replacement was an ugly noise,
   which is normally resonance and drive tuning. Same brand, same drive generation, same
   likely result. §3c lists exactly one of six precision suspects that the Delta genuinely
   fixes — tuning, notch filters, low-speed smoothness — and this option is the one that gives
   that up.

### The actual candidate (listing, 2026-09-18) — and the one number that could invert it

The owner sent the listing: **`60伺服600W套装3000转1.91NM`** — a 600 W kit, not 700 W.

| | old `60E7L-M01330` | candidate |
|---|---|---|
| power | 0.4 kW | 0.6 kW |
| **rated torque** | 1.27 N·m | **1.91 N·m** (+50%) |
| **rated speed** | 3000 r/min | **3000 r/min** — unchanged |
| flange | 60 mm | **60 mm** |
| current | 2.6 A | 4 A |
| encoder | unrecorded | 17-bit **magnetic** |
| **rotor inertia** | **unrecorded** | **0.65×10⁻³ kg·m²** |
| shaft | unrecorded | Ø14 mm, key 5×20, length 28 mm |

✅ **Three worries from the section above are answered by the listing itself.** It is
**3000 r/min**, so it is the torque case and not the rpm case — no extra pulses per second are
needed. It is a **60 mm flange**, so the 80 mm re-plating risk is gone. And it lists
**position mode with a pulse signal cable included**, so unlike the `-F` it takes pulses.

⚠⚠ **But `0.65×10⁻³ kg·m²` of rotor inertia is the number to stop at.** On a ball-screw
axis the reflected load is *small*, so the **rotor can dominate the total**, and then more
torque does not mean more acceleration. Estimating the load for this machine — 10 mm lead,
~15 kg moving mass, a ~Ø16×600 mm steel screw:

```
J_mass  = m(lead/2π)^2        ≈ 0.038e-3
J_screw = ½mr^2               ≈ 0.030e-3
J_coupling                    ≈ 0.020e-3
J_load                        ≈ 0.088e-3 kg·m²   — far below either rotor
```

Angular acceleration is `τ / (J_rotor + J_load)`:

| | `J_total` | α (rad/s²) |
|---|---|---|
| old, **if** its rotor is 0.25×10⁻³ | 0.34×10⁻³ | **3750** |
| old, **if** its rotor is 0.45×10⁻³ | 0.54×10⁻³ | 2360 |
| new 600 W, rotor 0.65×10⁻³ | 0.74×10⁻³ | **2590** |

⚠⚠ **So if the old motor's rotor is around 0.25×10⁻³, the 600 W accelerates roughly 30%
*slower* despite 50% more torque** — it spends the extra torque turning its own rotor. If the
old rotor is nearer 0.45×10⁻³ it is a small gain instead. **The whole comparison turns on one
figure nobody has: the old motor's rotor inertia.**

⚠ These are estimates from assumed mass and screw dimensions, not measurements. They are the
right *shape* of the calculation; redo them with the real numbers before ordering.

> **Ask the supplier two things: the old motor's rotor inertia, and whether a
> low-inertia 600 W variant exists.** On a short-move gantry a low-inertia motor of modest
> torque beats a high-inertia one of greater torque.

### ⚠ And the complaint was never about torque

§3c records why the servos were replaced: *"healthy, but their precision was low"* — and the
noise. **Neither is a torque problem or a speed problem.** This candidate buys torque, which
was not the complaint; it keeps the same drive generation, which is where the noise most
likely came from; and its 17-bit **magnetic** encoder is resolution, not accuracy — and §3c
already showed the encoder was never the limit, because the command step is 10 µm.

⚠ The listing's **"精确 0.01mm"** is marketing: 0.01 mm is exactly the existing command step,
and the figure is given with no definition of what is being measured.

### Four things to check before ordering

1. ⚠ **The old motor's rotor inertia** — the calculation above turns on it.
2. ⚠ **Shaft and mounting**: Ø14 mm, key 5×20 mm, 28 mm long, 60 mm flange, ~49 mm bolt
   square, 50 mm pilot. **Measure the old motor and compare all five** — the flange matching
   does not guarantee the shaft does.
3. **Is it the same brand as the old drive?** If it is, §3's documented `CN1` guide
   (`5#`/`6#` `5V+`, `21#` pulse−, `22#` direction−, or `7#` `24V+`) applies and the wiring
   risk is **zero** — which is this option's real advantage over the Delta.
4. **4 A against 2.6 A** — check the panel wiring and breaker for three of them.

### What decides the rest

§3c's scope measurement on `PA0` / `PA3` / `PA4`. It says how many pulses per second the board
can actually produce, which bounds what **any** motor can deliver here. ✓ This candidate does
not depend on it — at 3000 r/min it asks no more of the wire than today's motor does — but
anything faster would.

## ⚠ 3d. The control cables were cut (2026-09-18) — what that costs and what it does not

Owner, same day: *"I have cut all the wires."* Recorded because it changes what evidence is
still recoverable, and because this document had asked for the opposite.

⚠ **Narrowed 2026-09-19.** "All the wires" meant the **drive end only**. Asked directly
whether the board-end terminations had been cut, the owner answered *"I didn't cut these at
all."* That agrees with the evidence: a 5× comparison of the board photographs taken before
the swap against one taken after shows all three headers — `X 軴`, `Y 軴 1`, `Y 軴 2` — reading
**blue, red, red, black** identically, with a white conductor passing *behind* the red without
landing on a pad. (That last detail is why the low-zoom reading of "white on pad 2" was wrong
and was never asserted.) So the board end is intact by two independent routes, and the fault
of §3f below is **not** at the board.

**What is NOT lost — the question that actually blocks the rewiring.** "5 V or 24 V?" was to
be settled by reading the old cable's common conductor (pins `5#`/`6#` vs `7#`). That route is
gone, and it does not matter: the question is really *what voltage do the gantry board's
outputs run at*, and that is measured **at the board**, whose `X 軴` / `Y 軴 1` / `Y 軴 2`
headers are untouched. Meter from each of the four conductors to board ground, powered and
idle. ✓ The photograph of those headers also preserves the colour order per pad.

**What IS lost, and how much.** Which old-drive pin each conductor landed on. That is needed
only to refit the **old** drives — and §3 above documents the old drive's own wiring guide
(`5#`/`6#` `5V+`, `21#` pulse−, `22#` direction−, or `7#` `24V+`), so it is **re-derivable**
once the voltage measurement above is done.

⚠ **So the fallback survives; it now costs re-terminating three cables rather than
re-engineering anything.** That is worth stating plainly, because a cut cable feels more final
than it is.

⚠ **The one thing still worth protecting, now:** label each cut bundle with the axis it came
from. If the three bundles are mixed, `X`, `Y1` and `Y2` become indistinguishable at the
board end, and that *would* be a real loss — the racking invariant depends on knowing which
side is which.

## ⚠⚠ 3c. Why the servos were replaced — and why that probably was not the cause (2026-09-18)

The owner's reason, asked and answered: *"they were healthy, but their precision was low — I
wanted to upgrade."* That is the single most useful sentence in this section, because it names
the symptom the whole project exists to fix, and because **the upgrade probably does not
address it.** Recorded here before more money is spent on the same theory.

### The encoder was never the limit

| | old `60E7L-M01330` | new `ECMA-C20604RS` |
|---|---|---|
| encoder | ✓ **serial, 4 conductors** (2026-09-19) — so a communication-type encoder, not a 2500 ppr quadrature one | **17-bit**, 1,280,000 pulse/rev at the drive |

⚠ **The host commands `100 pulses/mm`. That is a 10 µm step — the finest position this machine
can even ask for.** Through a 10 mm-lead screw that is 1000 pulses per screw revolution. Even
the 2500 ppr figure this row used to guess already resolves ~1 µm at the screw, **ten times
finer than the command step**. The Delta makes it ~0.008 µm.

✓ **Narrowed 2026-09-19, and the conclusion gets stronger.** Asked how many conductors the
encoder cable carries, the owner counted **four: red, black, blue, yellow.** Four conductors is
a **serial** encoder — `+5 V`, `0 V`, and a differential data pair — not an incremental
quadrature one, which needs at least `A±`, `B±`, `Z±` and a supply. Serial encoders in this
class are typically **17-bit** (131,072 counts/rev) or finer, roughly **50× the guess this row
carried**. So "the encoder was never the limit" moves from likely to near-certain, and the
resolution gap between the old motors and the Delta is probably small.

✓ Four conductors also means **no battery pair**, so the encoder is single-turn or serial-
incremental and loses position at power-off — which is why this machine homes at every
startup and has home sensors to do it with. The count is consistent with the machine's own
behaviour, which is the kind of cross-check this document prefers to a datasheet.

⚠ The exact bit depth is **not** established — only that it is serial and therefore not the
2500 ppr this row guessed. The drive model plate would settle it.

**Neither number matters, because the floor is upstream of both.** Buying encoder resolution to
fix a 10 µm command quantisation is buying the wrong end of the chain.

### The suspects, and which one the new servo actually reaches

| suspect | does the Delta fix it? | cost to investigate |
|---|---|---|
| ⚠ **Vendor step generation** — `FIRMWARE-FINDINGS` Finding 3: pulses made by **software toggling a pin inside a timer ISR, rewriting `ARR` every interrupt**, on TIM2/3/5 sharing one `ARR` word | ❌ **No.** Same board, same pulse train, arriving at a new drive | free — a scope on the STEP pin |
| Command quantisation at 10 µm | ❌ No — though a `-L` would let the gear ratio raise it | free (a parameter) |
| ⚠ Rust on the structure beside the rail (§3) | ❌ No | free — clean and inspect |
| ⚠ **No per-head camera calibration**: `HeadBank::usable_count() == 0`, no head has ever been measured against the flight camera | ❌ No | free — it is calibration work |
| Drive tuning, resonance suppression, low-speed smoothness | ✅ **Yes** — an A2 is a genuinely better drive than a generic one | the purchase |
| Encoder resolution | — already ten times finer than the command step, and ✓ **far more than ten** now the encoder is known to be serial | — |

⚠⚠ **Five of six suspects are untouched by the servo swap, and four of those cost nothing to
investigate.** The purchase is not wasted — the A2's tuning, notch filters and vibration
suppression are real — but it is not at the top of this list.

### ⚠ And a tighter drive can make a jittery command look *worse*

A loose drive low-pass-filters a ragged pulse train. A tight one **tracks it faithfully.** So
if the imprecision really is ISR jitter, fitting a better servo can make the vibration more
visible rather than less. That is counterintuitive enough to be worth writing down before
somebody concludes the new drives are faulty.

### ⚠ Correcting this document: the pulse link *does* bind, once precision is the goal

§6 said the 200 kpps open-collector ceiling "does not bind". That was true **at 100
pulses/mm** and it stops being true the moment finer steps are wanted, which is exactly what
the owner wants. With a 10 mm lead screw and the motor's rated 3,000 r/min (500 mm/s):

| pulses/mm | step | bus-limited speed | screw-limited speed | what limits |
|---|---|---|---|---|
| **100** (today) | 10 µm | 2000 mm/s | 500 mm/s | the screw |
| **400** | **2.5 µm** | **500 mm/s** | 500 mm/s | **balanced — 4× finer, free** |
| 1000 | 1 µm | 200 mm/s | 500 mm/s | the bus |

✓ So **~400 pulses/mm is the sweet spot**: four times the resolution at no cost in speed.
⚠ It is not a tweak — it rescales the wire unit under every migrated coordinate, so it is a
deliberate migration with the ruler check afterwards, not a parameter nudge.

### ⚠⚠ Except the board almost certainly cannot emit 200 kpps — INFERRED, and testable

Finding 3 says each pulse edge is a **software toggle inside an ISR**, so one complete pulse
costs **two interrupt entries**, and X/Y are **three coordinated channels**. On a 168 MHz
Cortex-M4:

| pulse rate | interrupts/sec (3 ch × 2) | cycles available per interrupt |
|---|---|---|
| 200 kpps | 1,200,000 | **140** — not feasible; entry/exit alone is ~30–40 |
| 50 kpps | 300,000 | 560 — tight |
| 20 kpps | 120,000 | 1400 — comfortable |

⚠ At 100 pulses/mm, **50 kpps is 500 mm/s — exactly the screw's limit.** If that estimate is
near right, the vendor firmware is *already* the binding constraint on speed, and there is
**no headroom at all** to trade rate for resolution.

⚠⚠ **Which would make the vendor firmware the single cause of both complaints — the speed
and the precision — and neither a new servo nor a new bus is what removes it.** Own firmware
removes it; EtherCAT removes it by removing the board. Both are large. Neither is justified by
this arithmetic alone.

> **⚠ This is an estimate from the instruction count, not a measurement.** It is the cheapest
> high-value test available: **put an oscilloscope on the STEP pin** (`PA0`, `PA3`, `PA4` —
> Finding 3) during a fast jog and read the maximum rate and the edge jitter. One afternoon
> settles whether the vendor firmware is the bottleneck, how much room there is to raise
> `pulses/mm`, and whether own-firmware or EtherCAT would buy anything real.

## ⚠⚠ 3f. The old servos, refitted — `X` alarms the moment it is commanded (2026-09-19)

The owner refitted the three **old** servos (the `-F` blocker of §6 makes the Delta drives
uncommandable, so the fallback of §3c was taken). On reset the three axes behave differently:
**one runs, one does not move, one turns the wrong way.** Swapping the two `Y` cables changed
nothing — and whether the symptom *followed the motor* or *stayed with the board channel* is
still unanswered, which is the single question that splits the problem space.

⚠ **Restated 2026-09-19, and it is two facts rather than three.** Asked again, the owner
described it precisely: *"the X axis does not move at all"* and *"the two Y axes each turn in
the opposite direction to the other."* That reconciles with the first report — "one runs, one
does not move, one turns the wrong way" was the two `Y` motors plus a dead `X` — and it
collapses the list:

| axis | what is actually observed | is it a fault? |
|---|---|---|
| `X` | motionless, drive latched in `Er-4` | **yes, one fault** |
| `Y1` / `Y2` | turn opposite each other | ⚠ **possibly not** — see below |

**`X` is not a second fault.** A servo drive that has latched an alarm switches its power
stage off and ignores incoming pulses until the alarm is cleared. "It does not move" is the
*consequence* of `Er-4`, not an independent symptom, and the first diagnostic step is
therefore to clear the alarm (`RESET`/`ARST`, or a full power cycle) and record which of three
things happens: it returns immediately with no command (a standing fault — encoder, phase or
drive), it returns only on a command (the §3f motion-path split below), or it does not return
(a transient from the rewiring, and nothing more).

### ⚠⚠ Counter-rotating `Y` motors are not by themselves evidence of a miswire

The owner's question was whether the drives are direction-specific and were wired the wrong
way round. They are not: no servo drive is handed, and shaft direction comes from the `DIR` /
`SIGN` signal, from a drive parameter, or from the `U`/`V`/`W` order. Two things follow, and
the second is a safety-adjacent one:

⚠⚠ **Direction must never be reversed by swapping two motor phases on a closed-loop servo.**
That works on an induction motor. Here it inverts the power stage without inverting the
encoder, which turns the position loop into positive feedback — runaway or an instant alarm.
Direction is changed by parameter or by the `DIR` signal, nowhere else.

⚠ **And the observation may be correct behaviour.** On a gantry driven by **two ball screws,
one per side** (§3, ball screw confirmed 2026-09-18), the two motors are commonly mounted
**mirrored**. Mirrored mounts mean the gantry travels straight only when the two shafts turn
**opposite** ways as seen from outside. Two independent things point that way:

- Swapping the two `Y` cables changed nothing. If the board issues the same direction bit to
  both `Y` channels and the mounts are mirrored, swapping them is a no-op — which is exactly
  what was observed, and it also retires the "did the symptom follow the motor or the channel"
  question for the `Y` pair.
- **The machine ran before with these same drives and motors.** If it counter-rotated then
  too, this is original geometry and not a fault. That is asked of the owner, not assumed.

**The zero-risk test, with both couplings open.** (1) Power off, turn each `Y` ball screw *by
hand* and record which way that side of the gantry travels. (2) Command "forward" and watch
which way each free motor shaft turns. (3) Compare: any motor turning against what step 1
showed that side needs is the one to reverse — **by parameter or `DIR`, not by phase.** The
couplings stay open until all three steps are done, because §3 records that **nothing on this
machine detects racking**: two `Y` axes driven against each other twist the gantry and no
sensor or software check sees it.

⚠⚠ **Recorded first in `docs/SAFETY-RESIDUALS.md`, 2026-09-19**, per the standing rule — both
the phase-reversal hazard and a narrowing it forces on that file's racking entry. The
"racking is prevented by construction" argument covers the host and the step generator and
silently assumes **both drives translate an identical pulse train into identical motion**. A
direction or gear-ratio parameter set differently on the two `Y` drives breaks that
assumption from inside, where no code this project writes can see it.

⚠ **Extended the same day**, after the owner asked whether the **encoder** data pair could be
swapped on one motor instead: it is the same positive-feedback hazard from the other side, it
risks scrambling `U`/`V`/`W` commutation into a symptom indistinguishable from the `X` fault
being chased, and the encoder board lives inside the motor housing. ⚠ The encoder **type** on
`60E7L-M01330` is not recorded here — conductor count settles it — and was not guessed.

### What the drive displays actually read

Read off the owner's photograph, rotated 90° and contrast-boosted (the drives are mounted on
their side, so the digits run vertically in the raw frame):

| drive | display | state |
|---|---|---|
| top — the one wired to `X` | **`Er-4`** | alarm |
| middle | `-   0` | no alarm |
| bottom | `-   0` | no alarm (partly obscured by a cable) |

⚠ **What `Er-4` means on this drive is NOT known, and is not guessed here.** These drives
carry only a generic `SERVO MOTOR DRIVE` label; this document records the **motor**
(`60E7L-M01330`, Haijie Jiachuang, §3) but has never recorded the **drive** model. The
alarm table cannot be looked up until that model plate is photographed. The reading `Er-4`
itself is from a blurred frame and is **awaiting the owner's confirmation**.

### What the timing establishes without the alarm table

The owner's words: *"as soon as I send a request, the first one, connected to the X axis,
gives an error."* So the drive is **silent at power-up** and alarms **only on a motion
command**. That ordering is evidence in its own right:

- An absent or miswired **encoder**, a bad **mains** feed, or a failed **motor-ID** check
  alarm at power-up. None of those is what is happening.
- A fault that appears only under command belongs to the motion path:
  **overcurrent / overload / excessive position deviation / runaway**.

Both roots of that family are cheap to separate:

| root | why it fits | §3 already records |
|---|---|---|
| **mechanical** — the `X` ball screw or rail binds | a bound screw draws current on the first commanded move ⇒ overload | **heavy rust on the structure beside the rail and ball screw** |
| **electrical** — `U`/`V`/`W` order, a loose phase, or a motor↔encoder↔drive mismatch | a swapped phase pair drives the motor against its own feedback ⇒ position error diverges immediately | the machine was rewired between "working" and now |

### ✓ The drives themselves report the counter-rotation (video, 2026-09-19)

The owner filmed the three drive faces while sending an **XY home**. 5.29 s, 1920×1080 at
60 fps; frames extracted and the displays rotated 90° (the drives are mounted on their side)
and contrast-boosted. Three things come out of it, and the second is the useful one.

**1. `Er-4` on the `X` drive is now unambiguous.** The blurred-still reading was right: four
glyphs, `E` `r` `-` `4`. ⚠ It is still only a *string*; its meaning remains unlooked-up,
because the drive model plate has still not been photographed.

**2. ⚠⚠ Both `Y` drives show the same live quantity, and only one of them shows a minus.**

| drive | display |
|---|---|
| `Y` upper | `r` ␣ `190` |
| `Y` lower | `r` **`-`** `190` |

The value is not static — across consecutive frames the upper drive reads `190`, `189`, `190`,
`191`. A figure that jitters by ±1 is a **measurement**, not a stored parameter. The lower
drive carries a lit segment in the character position immediately before the digits, where the
upper drive's is dark: on a seven-segment cell, a single lit middle bar in that position is a
minus sign.

⚠ **Stated as a reading, not a certainty.** This is a bloomed, slightly out-of-focus LED seen
through video compression. What is solid is the *difference*: in every frame checked, the
lower drive has that segment lit and the upper does not. The owner can confirm it by looking
at the drive directly, and has been asked to.

**What it establishes.** The two magnitudes are equal and only the sign differs, so:

- ✓ **The electrical side of the `Y` pair is symmetric.** Equal readings mean both drives
  receive the same pulse rate *and* carry the same electronic gear ratio — unequal ratios
  would show as unequal numbers. That retires one half of the concern raised in
  `SAFETY-RESIDUALS.md` (2026-09-19) about differing drive parameters: the **gear** halves
  match. The **direction** halves do not.
- ✓ **Only direction differs, and direction is a parameter.** No deep fault is implied.
- ✓ **The direction check no longer needs an eye on a shaft.** Each drive reports its own
  sign, which is a better instrument than watching a rotating coupling.

⚠ This conclusion survives not knowing what the quantity *is* (speed in r/min is the natural
reading of an `r` prefix, but it is not confirmed and is not needed): whatever it measures,
one drive is positive and the other negative at equal magnitude.

**It does not establish that the counter-rotation is wrong.** The mirrored-mount case above is
untouched by this evidence, and the hand-turn test is still the thing that settles it.

### ⚠⚠ Both `Y` motors ran continuously for the whole clip — which is either fine or damage

Neither `Y` motor stops during the 5.29 s. Two readings, and they are not equally acceptable:

- **Couplings open** (as this document has been asking): expected and harmless. The gantry
  never moves, the home sensor never sees it, and a free motor spins until commanded to stop.
- **Couplings closed**: then the gantry was being **racked for five seconds**, by two motors
  pulling against each other at full torque, with §3's finding that **nothing detects it** — so
  no alarm, no stop, just wear on the rails and screws.

⚠ Asked of the owner as the first question on this clip, ahead of the diagnosis, because the
second reading calls for stopping rather than for more measurement.

✓ **Answered the same day: the couplings were open.** *"I opened the coupling screw and the
servo is not connected to the ball screw."* Nothing was racked, nothing was loaded, and the
harmless reading is the one that holds. ⚠ The racking residual is untouched — one occasion was
ruled out, not the mechanism.

✓ The owner also confirmed the minus sign **by eye on the drive**, so the counter-rotation now
rests on two independent readings rather than on frame extraction alone. The bloomed-LED
caveat above is discharged.

### What the video cannot settle

Whether the `X` drive was **already latched in `Er-4` before the home command**. The camera is
unstable for the first ~2 s and the `X` face is not legible until the frame settles. This
matters: a latched drive ignores pulses, so "it errors the instant I send the request" and "it
never received the request" are the same observation from outside, and only a **reset, then
command** sequence separates them.

### ✓✓ The drive model plate, finally (2026-09-20)

Photographed after three requests. The drive wired to `X` (the one in `Er-4`) carries:

| field | value |
|---|---|
| model | **`PS100-40N`** — the plate reads close to `P100S-40N`; the manual's own naming
  rule (below) confirms the family is spelled `PS100`, so the plate reading is corrected here |
| manufacturer | **北京海杰嘉创科技有限公司** — Beijing Haijie Jiachuang Technology Co., Ltd |
| input | 1PH AC200–240V, 50/60Hz |
| output | 3PH 9A MAX |
| ingress | IP20 |
| lot | `TRUD250513` |

✓ **Same manufacturer as the motor** (§3: `60E7L-M01330`, “HAIJIE JIACHUANG TECHNOLOGY
CO.,LTD”, `Un: 220V`), and the drive's `1PH AC200–240V` input brackets the motor's `220V`
rating exactly.

### ✓✓✓ The manual, read (2026-09-20) — the owner supplied the actual `PS100` manual PDF

Everything in the previous entry about a blocked network is now moot: the owner uploaded the
full 98-page `PS100` manual directly. What follows is read from it, page by page, not searched
for or inferred.

**✓✓✓ `Er-4` is alarm 4, and it is named, sourced, page 85 (fault code table) and page 87
(alarm handling table):**

| | |
|---|---|
| name | **`位置超差`** — *position excess deviation* (a following-error fault) |
| content | 位置偏差计数器的数值超过设定值 — *the position-deviation counter's value exceeded its set threshold* |

The alarm-handling table (page 87) breaks it down by **when it appears**, and one row is a
near-exact match for this machine's own words. Under *“main power and control lines
connected, pulse command applied, motor does not turn or reverses”* — which is `X` not moving
and the third axis's earlier wrong-direction report, in the manual's own language — the listed
causes are:

1. **编码器零点变动** (encoder zero point has drifted) → 重新调整编码器零点 (re-adjust the
   encoder zero point)
2. **编码器故障** (encoder fault) → 更换伺服电机 (replace the servo motor)

Other rows on the same fault give further causes, all consistent with what §3f already
suspected: detection range set too tight, position gain too low, insufficient torque (load or a
mechanical bind), command pulse frequency too high. None of these needs the alarm table
guessed at any longer — they are the manual's own words.

**✓✓ The encoder connector is documented, and it matches the four wires exactly (§4.2, page
13).** `CN2` is a 6-pin header, and only four pins are populated:

| pin | signal |
|---|---|
| 1 | `SD+` |
| 2 | `SD−` |
| 3 | NC |
| 4 | NC |
| 5 | `VCC` |
| 6 | `GND` |

Four live conductors — `VCC`, `GND`, and a differential `SD+`/`SD−` pair — for a *serial*
absolute encoder. This is the owner's *"red, black, blue, yellow"* read back from the drive's
own documentation, not inferred from conductor count alone as the 2026-09-19 entry had to do.
There is no `A`/`B`/`Z` channel on this connector at all, which finally closes that question
with a citation rather than a pattern.

**✓✓✓ The phase-swap warning is now the manufacturer's own words, not just this project's
reasoning (§4.1.2, page 12):**

> 电机输出 U、V、W 相序，必须和驱动器相应端子一一对应，接错电机可能不转或者飞车。**不能用调换三相端子的方法
> 来使电机反转，这一点与异步电机不同。**
>
> *"The motor's U, V, W phase sequence must correspond one-to-one with the drive's terminals.
> Wiring it wrong may cause the motor not to turn, or to run away. **You cannot use the method
> of swapping two of the three phase terminals to reverse the motor — this is different from an
> induction motor.**"*

"Not turn, or run away" is the fault-4 language again, word for word. `SAFETY-RESIDUALS.md` is
updated to cite this directly.

**✓✓ The correct, documented way to reverse a direction — for `Y`, if the hand-turn test
still finds it wrong — is a parameter, named and numbered (§7.1, page 57):**

| param | name | range | default |
|---|---|---|---|
| `PA15` | 指令脉冲方向取反 — *command pulse direction invert* | 0–1 | 0 |

Set it to `1` to reverse that axis's response to the same pulse train, with no wiring touched.
This is the parameter the 2026-09-19 safety entry described in the abstract (“direction is
changed by parameter or by `DIR`, nowhere else”); it now has a name.

**✓✓ New: the drive auto-identifies the motor from its encoder, and there is a code to check
against (§7.1, page 53).** `PA1` (型号代码, *model code*) is read-only — *“驱动器自动识别电机
型号，不用选择”*, the drive reads it off the encoder link itself. Table 7-1 lists the motor
codes a `PS100-40` recognises: `40-00130`, `40-00330`, `60-00630`, **`60-01330`**, `60-01930`,
`80-01330`.

⚠ **`60-01330` is the numeric tail of `60E7L-M01330`.** That is a real match — frame size `60`
and the same five trailing digits — and it is better evidence for compatibility than the
input-voltage bracket the previous version of this entry leaned on. It is not a byte-for-byte
match to the plate (`E7L-M` sits where the current catalogue's motors read `PS-A1C` or `-AC`,
per §2.3's naming rule — this motor is plainly an older or parallel product line from the same
maker, not one of the catalogue's current listed SKUs), so it is recorded as **strong
circumstantial evidence, not a confirmed listing**. The empirical answer is on the drive
itself: **read `PA1` on the `X` drive and compare it against `60-01330` and against the same
reading on the two healthy `Y` drives.** A mismatch, or a code the drive shows as unrecognised,
is direct evidence of an encoder-communication problem — and lines up with alarm `40`
(不支持机型, *unsupported motor model*) and `41` (需要切换电机型号, *current motor and the drive's
selected model disagree*), both documented two rows below alarm 4 in the same tables.

⚠⚠ **Correcting this entry's own earlier claim.** The 2026-09-20 version above said the
nameplate match *“rules out a motor/drive mismatch at the nameplate level.”* That overstated
it — the naming *scheme* does not match the catalogue's current motors at all, only the
numeric core does, and that is circumstantial until `PA1` is actually read. Left as a struck
correction rather than silently edited, per this document's own rule.

⚠ **The `-N` suffix's meaning is settled, and it is not what the previous version guessed.**
§2.2 (page 6) gives the naming rule as `P-S-100-40-□□□`, and the fifth field is: **特殊规格：
客户定制** — *“special specification: customer-customised.”* It is not a documented interface
variant analogous to a sibling company's `-CAN` suffix, as the previous entry inferred from a
different company's part number. That inference is withdrawn.

✓✓ **Found: alarm clear is a wired input, `DI2` / `CN1` pin `4`, labelled `AIRS`
(§5.1.2–§5.3.2 wiring diagrams, pages 35/40/43; §7.1 confirms `P3-1` = DI2's function code,
factory default `2` = 报警清除).** It is **not** a front-panel menu item in Chapter 6, and
this now says why: on this drive, alarm clear is a hardware signal, not a soft command.

⚠⚠ **And that raises a real question this project has not yet answered: does the gantry
board's link to each drive carry it at all?** Each `X`/`Y1`/`Y2` header on the gantry board
was photographed with **four conductors** (§3d). A `PS100` drive's `CN1` needs, at minimum,
`PULS+`/`PULS−`/`SIGN+`/`SIGN−` for motion alone — already four — before `SON` (enable),
`AIRS` (alarm clear), `COM` and `E24V` are even considered. ⚠ **If the board's four wires are
pulse/direction only, there is no path from the board to clear `Er-4` or to assert enable**,
and both must happen at the drive itself: a physical button wired to `AIRS`/`SON` if one
exists, or — since several of the alarm table's own rows fire *"at control power-on"* — a
power cycle, which the alarm-9 table entries suggest re-evaluates several fault classes fresh.
⚠ Not yet confirmed which; it depends on what those four board wires actually carry, which
this document has established for the *board* header colours (§3d) but not yet traced through
to what signal each one is.

⚠⚠ **A related mode exists but is not a self-service fix here.** `PA4` (control-mode
select, §7.1) lists a sixth value, `6`: `编码器调零模式` — *encoder zero-adjust mode* —
which is the kind of procedure that re-establishes the phase-to-encoder relationship after a
motor or cable has been reworked. This manual (a *"简易版"*, simplified edition, per its own
running header) does not walk through how to run it. More to the point: the alarm-handling
table's own remedy for *"encoder zero point has drifted"* (alarm 1, page 87) reads **請廠家
重調編碼器零點** — *"ask the factory to re-adjust the encoder zero point"* — not a user
procedure. `PA4=6` is recorded as existing, not as a recommended next step.

### ⚠⚠ There is no documented colour code for the `U`/`V`/`W`/`PE` power leads

Unlike `CN2` (§3f above, `SD+`/`SD−`/`VCC`/`GND` from the drive's own pinout), **the drive
manual names only the terminals** — `U`, `V`, `W`, `PE` — and says nothing about wire colour,
because it assumes whatever cable a matched motor shipped with. Colour-to-phase mapping, if it
exists at all, lives in the **motor's** own documentation or tag, not the drive's.

⚠⚠ **The order printed on this drive's main-circuit terminal strip is confirmed**, read
directly off a photograph of it (2026-09-20), matching §4.3 (page 14) exactly, just read from
the opposite end: `PE`, `W`, `V`, `U`, `N`, `C`, `D`, `P`, `NC`. ⚠ **Which physical hole sits
above which printed letter is not asserted from the photograph** — the label strip is set back
from the hole row at an angle, which parallax can shift in a still photo. That is read by eye,
in hand, not inferred from a picture.

⚠⚠ Getting the wrong three-phase *permutation* on `U`/`V`/`W` is not only a direction
question. The alarm-1 table (page 87) lists **`电机 UVW 引线接错`** (*motor UVW leads wired
wrong*) as its own cause, distinct from an encoder zero-point error — a wrong phase-to-encoder
relationship can produce weak or absent torque or instability, not just a reversed direction.
The safe way to find the right permutation without documentation is the zero-risk test already
in `SERVO-CHECK-WORKSHEET.md` §B2: enable with **no** motion command and watch the shaft —
rigid hold is correct, a buzz means try a different permutation with power off, a runaway or
drift means disable immediately. Never trialled under an actual motion command or a load.

### ✓✓✓ The `X` drive alarms with `CN1` disconnected (2026-09-20) — the fault is the drive

Asked whether the alarm persists with the command cable removed, the owner answered plainly:
*"No — I don't connect the controller's command wire, which is `CN1`, and it still errors."*

That single observation collapses most of this section's open questions, because it is the
alarm-4 table's **first** row, the one this document had read past while chasing the
motion-related rows below it (page 87):

| 运行状态 | 原因 | 处理方法 |
|---|---|---|
| **接通控制电源时出现** — *occurs when control power is applied* | **电路板故障** — *circuit-board fault* | **换伺服驱动器** — *replace the servo drive* |

A drive that raises `Er-4` with **nothing commanding it** is not reporting a following error
against a command; there is no command. Per the manufacturer's own table, that is an internal
fault and the remedy is replacement.

⚠ **Two independent facts exonerate the gantry board**, which is worth stating because the
owner's working theory that morning was that the board was at fault:

1. The alarm appears with the board **physically disconnected**. A cable that is not attached
   cannot be the cause.
2. **Both `Y` axes respond to that same board.** The 2026-09-19 video has both `Y` drives
   reading a live, jittering ±1 value (`r 190` / `r -190`) while the board commanded a home.
   A board that emitted nothing valid could not have produced that.

⚠ The board's **`X` channel specifically** is still unverified in isolation — no scope, no
frequency-counter reading has been taken on it. What is established is that it is not the cause
of *this* alarm. §5's scope measurement stays open on its own merits.

**What this closes.** The encoder-reseat, `PA1` comparison, `U`/`V`/`W` permutation and
motor-cable colour investigations were all downstream of "something external is making this
drive unhappy". They are not wrong, but they are **no longer the leading hypothesis** and
should not be pursued ahead of simply replacing the drive.

**What it does not close.** Whether the *motor* on `X` is also damaged is untested — a drive
can fail on its own, but the swap that proves the motor good has not been run. The free
confirming test remains: connect a known-good `Y` motor and encoder to the `X` drive, leave
`CN1` off, power up. Still `Er-4` → certain.

### ✓✓ What `CN1` actually carries (§4.4, pages 15–21) — and the one thing it does not

Read in full while answering a controller-selection question. Four findings, and the last one
has a safety consequence recorded in `SAFETY-RESIDUALS.md`.

**1. Pulse input tops out at 500 kpps — but only differentially** (§4.4.3, page 17):

| mode | max frequency | min pulse width |
|---|---|---|
| **差分** differential (line driver) | **500 kpps** | 1 µs |
| 集电极开路 open collector | 200 kpps | 2.5 µs |

✓ This settles a figure this document had been carrying from the Delta comparison. At the
migrated `100 pulses/mm` a 500 mm/s move needs 50 kpps; even at **`400 pulses/mm`** — the
2.5 µm step §3c argued for — it needs 200 kpps, comfortably inside the differential ceiling.
**The pulse link does not bind, provided the differential input is used.**

⚠⚠ **And a damage warning, same page:** *"`PULS+`/`PULS−` and `SIGN+`/`SIGN−` only support
signal levels **below 5 V**; above 5 V an external series resistor is required or the drive
will be damaged."* Any controller chosen for this machine must drive these at 5 V. A 24 V
open-collector output wired directly destroys the drive.

**2. `CN1` carries `RS485`** — `RSA` pin 26, `RSB` pin 10, and §2.1 lists Modbus RTU as the
drive's communication method. ✓ This is a path for the host to read alarm codes and position
**directly from each drive**, instead of photographing a seven-segment display. Not yet used;
recorded because it removes the blindness this week's debugging ran into.

**3. Alarm clear is `DI2`, `CN1` pin 4 (`AIRS`)** — already recorded above; the full pin list
confirms it, alongside `DI1` pin 20 (`SON`, servo enable), `DI3` pin 19 / `DI4` pin 3 (`CCWL` /
`CWL` drive inhibit).

**4. ⚠⚠ The only encoder-related output is the `Z` phase.**

| pin | signal |
|---|---|
| `OZ+` 30 / `OZ−` 15 | 编码器 Z 相信号差分输出 — encoder **Z-phase** differential output, 3.5–4 V |

There is **no `A`/`B` frequency-division output**. So no controller fed from these drives can
read shaft position — only one index pulse per revolution. ⚠ **That makes the racking
detection in `SAFETY-RESIDUALS.md` unachievable with the drives now fitted**, not merely
blocked pending investigation, and that entry is hardened accordingly. Closing it needs new
hardware: drives with `A`/`B` output, external scales on the `Y` axes, or — partially — a
Modbus poll over the `RS485` above.

### The decisive test, not yet performed

**Uncouple the `X` motor from the ball screw and re-send the same command.**
Alarm clears → mechanical. Alarm persists → electrical, and then, in order: `U V W` order
across all three drives compared against each other; every `X` phase terminal re-torqued; the
motor↔encoder↔drive triples traced by eye; the `X` encoder connector re-seated. A second,
five-second check runs alongside it: with power off, turn the `X` ball screw **by hand**.

⚠ The "electrical" row and the third axis's **wrong direction of rotation** are the same
failure mode seen from two sides — a swapped phase pair or a crossed encoder. They should not
be diagnosed as two separate faults.

### The two axes that do *not* alarm

⚠ **Superseded 2026-09-19 by the restatement above.** This paragraph read *"a drive that
shows no alarm and still does not turn is not failing — it is not being commanded, or not
enabled"*, and was written when the report was thought to include a `Y` motor that did not
turn. It does not: **both** `Y` motors turn. Nothing on this machine is currently in the
silent-and-still state this paragraph describes, so the `CN1`-and-enable thread it opened has
no symptom to chase and is withdrawn. Kept rather than deleted because the reasoning is sound
and will apply if that state ever appears.

⚠ **Racking, restated because this section is about jogging `Y`.** `Y1` and `Y2` turning
opposite ways twists the gantry, and §3 records that **nothing on this machine detects
racking** — no sensor, no software check. Both `Y` couplings stay loose until the directions
are confirmed by eye on the motor shafts. And the standing residuals are unchanged: the
safety wiring is **single channel**, there is **no external device monitoring** and **no guard
interlock**, and **the E-stop needs a person** — nothing stops this machine automatically
except software that may itself have failed.

## 4. Consequences for the codebase

1. **`AXES = 4` (X/Y/Z/R) is wrong.** Per-head Z steppers and per-head home sensors are
   confirmed. The real topology is a gantry group plus N head axes.
2. **Where is R (rotation)?** Not identified in any photograph. The `Z1..Z12` connectors
   are Z only. Either rotation lives on another board, is mechanically shared, or is
   carried on an unidentified header. **Unresolved — do not assume it exists per head.**
3. **The step generator needs axis *groups*.** `smt_firmware::stepgen` applies Bresenham
   with a single dominant axis across all axes. Applying that to gantry **and** nozzle Z
   together is wrong: a slow Z would drag the gantry off its commanded feed rate. Correct
   structure: one tightly-coordinated group for the gantry (X, Y1, Y2), with the head Z
   axes generated independently. The algorithm itself generalises; it must simply be run
   per group.
4. **Host link may not be serial.** `smt_contract::runtime_contract::SerialLinkProof` is
   built specifically around UART health. If the link turns out to be Ethernet/UDP, that
   proof needs a sibling — this is exactly the kind of change the contract layer was
   designed to absorb, but it is not free.

## 5. What to verify next, in priority order

0. ~~**Were the couplings open in the 2026-09-19 video?**~~ ✓ **Answered: open.** No racking
   occurred. The per-side direction check (`SAFETY-RESIDUALS.md`, same date) can proceed at
   no risk — but the **first home commanded after re-coupling** is done with a hand on the
   E-stop, because `NoControllerSideTravelLimit` means nothing stops a gantry homing the
   wrong way.
0b. ~~**The old drives' model plate, and the alarm table**~~ ✓✓✓ **Done. `Er-4` =
   `位置超差` (position excess deviation), page 85/87 of the owner-supplied manual.**
   **New, from the manual: read `PA1` on the `X` drive and compare it to `60-01330` and to
   the same reading on the healthy `Y` drives** — a mismatch points straight at the encoder
   link. **Re-seat the `X` encoder connector at both ends first** (✓ confirmed 4-pin: `SD+`
   `SD−` `VCC` `GND`, so a half-seated contact on that differential pair is the commonest
   cause of an encoder alarm — five seconds, costs nothing if wrong). Then clear the `X`
   alarm (likely a wired `CN1` input, not a panel menu — confirm via the `P3` group), **then**
   command home, and record whether the alarm returns at once, only on
   the command, or not at all — that sequence is the only thing separating "it errors
   instantly" from "it never received the command". Uncouple `X`, re-send, and turn its ball
   screw by hand with power off. With both `Y` couplings open, hand-turn each `Y` screw and
   record which rotation moves that side of the gantry forward: **opposite answers mean the
   counter-rotation is correct and there is nothing to fix.**
1. **Y2 slaved in the drive, or a second controller axis?** (decides the axis count)
2. **What do `Z1..Z12` carry — step, or select?** (decides the head control loop)
3. **Where is R driven from?** (may not exist as we modelled it)
4. **Is the RJ45 populated with a PHY and was it used?** Capture live traffic on both the
   UART header and the Ethernet port before the machine is repurposed. The legacy report
   says RS-232; the jack says maybe otherwise. Evidence beats both.
5. **Locate the second (blow) manifold** and confirm the per-head valve pairing.

---

## 6. Servo replacement — 2026-09-18 (owner)

The owner has fitted **Delta ASD-A2-0421-F** drives and **ECMA-C20604RS** motors (400 W,
220 V, 60 mm frame) in place of **all three** gantry servos — X, Y1 and Y2 (owner,
2026-09-18, answering "which axis" with "all three of them").

Everything in this section marked **MANUAL** is read out of the owner's own copy of
`DELTA_IA-ASD_ASDA-A2_UM_EN_20230510`, with the page number given. That is a stronger
source than anything else in this file, and it supersedes the guesses the section was
first written from.

⚠ **`CLAUDE.md` said the owner "has explicitly decided not to replace the motion hardware
right now". That is no longer true of the gantry drive train** — the whole of it is new. The
brief is corrected in the same commit as this entry, which is the order the project's own
standing rule requires. What has *not* changed is the part that bullet was really about: both
STM32 controller boards keep their factory firmware and are not being replaced.

### ⚠⚠ STOP — an `ASD-A2-0421-F` has no pulse input at all (MANUAL p. 1-6)

This is the first thing to check, before any 220 V goes anywhere, and it may mean the wrong
part was bought three times over.

The final letter of the drive model is the **Model Type**, and p. 1-6 tabulates what each
type can do. Reading the **`F`** column:

| capability | `L` | `U` | `E` | **`F`** | `M` |
|---|---|---|---|---|---|
| **Pulse Input** | O | O | X | **X** | O |
| Analog Voltage Control | O | O | X | **X** | O |
| DMCNET | X | X | X | **O** | X |
| EtherCAT | X | X | O | X | X |
| CANopen | X | X | X | X | O |
| PR mode | O | O | O | O | O |
| RS-485 (CN3) | O | O | X | O | O |
| STO | X | X | **O** | X | X |

**`A2-F` is the DMCNET fieldbus model. Pulse input is `X` — it does not accept step/dir.**
The `CN1` connector still carries the `PULSE` / `SIGN` pins physically, because the pinout is
shared across the series, but this drive will not act on them.

⚠⚠ **Settled 2026-09-18 by a photograph of the drive's own label: it really is `-F`.**

```
MODEL: ASD-A2-0421-F        POWER: 400W
INPUT:  200~230V 3PH 50/60Hz 1.86A
        200~230V 1PH 50/60Hz 3.22A
OUTPUT: 110V 0-250Hz 2.6A
Version: 01.747             A20421FW17210675
```

The serial decodes (p. 1-2) as Wujiang plant, **year 2017, week 21** — these are not new
stock, which bears on whether they can be exchanged rather than resold.

#### ⚠ Challenged by the seller on 2026-09-18, and re-verified

The owner relayed the seller's position: *"the `ASD-A2-0421-F` fully supports pulse input;
it is one of the main control methods of this drive."* That is worth taking seriously rather
than defending the earlier answer, so the claim was re-checked from scratch. It does not
survive. **Four places in the owner's own manual say the same thing, and they are independent
of one another:**

1. **p. 1-6**, model-type table: for the `F` column, **Pulse Input = `X`** and Analog Voltage
   Control = `X`. `O` for `L`, `U` and `M`.
2. **p. 3-74 note ∗6** (220 V series) and **p. 3-79 note ∗5** (400 V series), both on the
   Communication Mode connection example: **"A2-F only supports DMCNET mode."**
3. **§3.12.5, p. 3-74**, the 220 V Communication Mode wiring diagram — the one that footnote
   sits on. Its `CN1` block runs `VDD 17`, `COM+ 11`, `COM- 45,47,49`, `DI1`–`DI8`, `DO1`–`DO5`,
   `OA`/`OB`/`OZ`, `OCZ`. **There is no `PULSE`, no `SIGN`, no `HPULSE`, no `HSIGN`, no
   `PULL HI` anywhere on it**, and `DI1`–`DI4` read **"Reserved"**. Four pages earlier,
   §3.12.1 *Position (PT) Control Mode* shows all eight pulse pins and `DI1 = SON`.
4. **p. 8-40**, `P1-01` (Mode and Control Command): *"Default: `0x000C` (for EtherCAT models),
   **`0x000B` (for DMCNET models)**, `0x0000` (for other models)"*. `0B` is the DMCNET/CANopen
   mode row; `00` is `PT`. A DMCNET drive ships in DMCNET mode, not in PT.

⚠ **Where the seller's message is checkable, it is wrong**, which is the reason to weigh it
lightly rather than a reason to be pleased:

| seller's message | MANUAL p. 3-34 |
|---|---|
| "pin 43 (`HPULSE`)" | **43 is `PULSE`**; `HPULSE` is **38** |
| "pin 36 (`HSIGN`)" | **36 is `SIGN`**; `HSIGN` is **46** |
| "pin 41 (`Pulse`)" | 41 is **`/PULSE`**, the inverted half |

The "500 kpps line driver / 200 kpps open collector" figures are real, but they are from the
**series-wide** specification table on p. 11-1, which covers `L`, `U` and `M` as well. Quoting
them establishes nothing about `-F`. The message reads as generic ASDA-A2 text rather than as
a reading of this model type.

#### ⚠ The full model matrix — nothing gives both the linear scale and `STO` on a pulse link

Found while answering the owner's EtherCAT question, and it bears directly on the order that
is about to be placed. There are **two** model-type tables in this manual: p. 1-6 for the
`A2` series, and p. 1-16 for the **`A2-XN`** series (`LN` / `EN` / `FN` / `MN`). Read together:

| `ASD-A2-0421-` | pulse in | linear scale (`CN5`) | EtherCAT | `STO` |
|---|---|---|---|---|
| **`L`** | ✅ | ✅ | — | — |
| **`U`** | ✅ | ✅ | — | — |
| **`LN`** | ✅ | ❌ | — | ⚠ ✅ |
| **`E`** | ❌ | ✅ | ✅ | ⚠ ✅ |
| **`EN`** | ❌ | ❌ | ✅ | ⚠ ✅ |
| `F` (fitted) | ❌ | ✅ | — | — |

Every `A2-XN` model has `STO`; **no `A2-XN` model has `CN5`** (p. 1-16, full-closed loop = `X`
across `LN`, `EN`, `FN`, `MN`).

⚠⚠ **So on a pulse-commanded link you can have the linear scale (`-L`/`-U`) or `STO`
(`-LN`), not both.** The only model with both is **`-E`**, and `-E` is EtherCAT-only.

⚠ **The `STO` ticks carry a caveat that must travel with them.** The manual's own note 3 on
p. 1-16, repeated at §3.14.7 and §3.14.8, reads: *"STO certification application is in
progress."* The `CN-STO` connector is genuinely dual-channel — `STO_A±`, `STO_B±`, plus two
N.C. relay alarm outputs — and §3.14.8 says the function *"is controlled by the motor current
from two individual circuits"*. That is the right **architecture** for
`SafetyResidual::NoRedundantSafetyChannel` and `NoExternalDeviceMonitoring`. It is **not a
certification**, and a single-channel E-stop button wired into it is not a safety controller.
Fitting `STO` would be the first real move toward retiring those residuals; it would not
retire them on its own, and nothing in `SafetyResidual::AS_BUILT` changes on the strength of
a purchase order.

#### `-L` or `-U`? Either. Buy on availability, not on features (2026-09-18)

The owner asked whether `ASD-A2-0421-U` is the better choice. `-U` is a strict superset of
`-L`, so it is never *worse*; the two things this machine needs are identical on both:

| | `L` | `U` | does this machine use it? |
|---|---|---|---|
| **Pulse Input** | O | O | **yes** — the whole point |
| **Full-closed loop (`CN5`)** | O | O | **yes** — the linear scale |
| RS-485 (`CN3`) | O | O | not today |
| Analog voltage control | O | O | no |
| DI expansion port (`CN7`) | **X** | **O** | **no** — `CN1` already has 8 DI, and three of them are being *disabled* |
| E-Cam | **X** | **O** | **no** — `PR`-mode cam profiles (flying shear, rotary cutter); this gantry is commanded in `PT` |
| `STO` | X | X | neither has it; only `A2-E` does |

`CN7` is *"for ASDA-A2-U only"* (MANUAL p. 3-4, §3.10) and E-Cam is §7.11, headed *"A2-L does
not support this function"*. Both are real capabilities and both are idle on this machine.

**So: take whichever is in stock or cheaper, and do not pay a premium for `-U`.** If `-U` is
the one available, that is a fine outcome and nothing downstream changes.

⚠ **Whichever letter is chosen, buy all three the same.** Mixing `-L` and `-U` across X, Y1
and Y2 is a maintenance trap, and on Y1/Y2 specifically the two drives must behave
identically — §3 records that a mismatch between them twists the gantry and that **nothing
detects racking**.

#### The manual names the letters in plain words (MANUAL p. 1-16)

Found while answering a later question, and it is the shortest statement of the whole matter
— one line, directly under the model-type table:

> **`L: pulse type`   `E: EtherCAT`   `F: DMCNET`   `M: CANopen`**

`L` is *called* "pulse type". `F` is *called* "DMCNET". This is a fifth independent place,
and it needs no interpretation at all.

#### ⚠ Can the drives be reached over the gantry board's Ethernet port instead? (2026-09-18)

The owner asked whether the pulses could come through the network port on the STM32 board,
which is a reasonable thing to ask when both the board and the drive have an RJ45 on them.
**No, for three separate reasons, each sufficient on its own.**

1. **The board's Ethernet port is the host uplink, and no motion leaves through it.**
   `192.168.1.116:1000` is where this software *sends intent* in the vendor's ASCII datagrams.
   The step/dir pulses are generated inside the STM32 and leave on the `X 軴` / `Y 軴 1` /
   `Y 軴 2` headers (§3). There are no pulses on the network port to redirect.

2. ⚠ **DMCNET's RJ45 is not Ethernet.** This is the trap in the question. MANUAL §3.9.2
   (p. 3-66): `CN6` is *"a standard RJ45 connector"*, but its pins are `DMCNET_1A` / `DMCNET_1B`
   and `DMCNET_2A` / `DMCNET_2B` — **two differential bus lines at up to 20 Mbps**, Delta's
   proprietary motion bus, connecting to *"the host controller or motion control card"*. It is
   not TCP/IP, not Ethernet, not EtherCAT. A PC NIC or a switch cannot speak it. The RJ45
   shell is the only thing the two connectors share.

3. **Neither board will be reflashed** — this project's own standing decision (`CLAUDE.md`),
   taken because the head board's image could not be read out for backup and Gate 3 of
   `docs/commissioning-gates.md` forbids erasing an unbacked-up chip. So even if an STM32
   could be made to bit-bang a 20 Mbps differential motion bus, we have decided not to touch
   its firmware.

**What would actually work, cheapest first:**

| | what it costs | verdict |
|---|---|---|
| **A. Exchange the drives for `-L` or `-U`** | three drives | ✅ Everything already planned works unchanged. Motors stay, linear-scale plan stays, `C3-1` wiring stays. |
| **B. Add a Delta motion controller that speaks DMCNET** | a Delta PLC / motion card, plus a new integration | ⚠ Genuinely works — it is what the `-F` is built for — but the gantry board stops doing motion and a second vendor's controller takes over X/Y1/Y2. More expensive than exchanging three drives, and a different project. Named here rather than proposed, per `CLAUDE.md`: a hardware blocker gets said out loud and asked about, not routed around. |
| **C. RS-485 / Modbus on `CN3`** | nothing | ❌ Closed by the manual. `-F` does have RS-485, but note 1 on p. 1-16 reads *"You can only read PR parameters through communication in DMCNET mode."* And even where Modbus position writes work on an A2, they are register writes at tens of Hz — not the coordinated interpolated motion a placement gantry needs. |

⚠ If exchange turns out to be impossible because the units are 2015/2017 stock, the `-F`
drives still have real resale value to anyone running a Delta DMCNET or CNC system. That is a
commercial route to the same place, not an engineering one.

#### ⚠ Round two, 2026-09-18: the seller's own pin numbers changed

Pressed, the seller replied that the claim *"is directly confirmed in Delta's official
documentation"* and cited Chapter 6 (Control Modes of Operation), Chapter 11
(Specifications), parameter `P1-00`, and a Delta Brazil support page. Two things are worth
recording, because both are checkable without trusting either side.

**First, the pin numbers moved between the two messages, and the seller called them the
same.** Message 2 says *"PULSE (41), /PULSE (43), SIGN (37), /SIGN (36) — exactly the pins I
gave you before"*:

| pin | seller, msg 1 | seller, msg 2 | MANUAL p. 3-34 |
|---|---|---|---|
| 41 | `Pulse` | `/PULSE` | **`/PULSE`** |
| 43 | `HPULSE` | `PULSE` | **`PULSE`** |
| 36 | `HSIGN` | `/SIGN` | **`SIGN`** |
| 37 | `Sign/Direction` | `SIGN` | **`/SIGN`** |

The two messages **contradict each other** on pins 43 and 36, and message 2 inverts all four
`PULSE`/`SIGN` assignments relative to the manual. A source reading p. 3-34 cannot give two
different answers for the same pin; a source generating plausible text can. That is not proof
the conclusion is wrong — it is a reason to want the drive tested rather than the argument
continued.

**Second, every citation offered is series-level, and the question is model-type-level.**

| cited | what it actually covers |
|---|---|
| Ch. 6, Control Modes of Operation | what `PT`, `PR`, `S`, `T` *are*, for the series. It does not map modes to model types — that is Chapter 1's job, and Chapter 1 is p. 1-6. |
| Ch. 11, Specifications | the table is headed **"11.1.1 ASDA-A2 220V Series"** and spans 100 W to 15 kW. One row per power rating, none per model type. |
| `P1-00` values 0 / 1 / 2 | correct, and present in the parameter table for every model. Holding a parameter is not holding the hardware path behind it. ⚠ The parameter that *does* distinguish by model type — `P1-01`, default `0x000B` for DMCNET models — goes unmentioned. |
| Delta Brazil support page, "ASDA-A2 series" | series-level again, by its own wording. |

⚠ **None of the four mentions model type at all**, and none addresses the `F` column of
p. 1-6, note ∗6 on p. 3-74, the `CN1` block of §3.12.5, or the `P1-01` default. Those are
still unanswered rather than rebutted.

#### ✓ The free test that settles it at the machine

This is a claim about a drive sitting on a bench, so it is testable without buying anything
and without the gantry:

1. Apply **control power only** — 220 V to `L1C` / `L2C`. Leave `R`/`S`/`T` unpowered, no
   motor, no `CN1` wiring. ⚠ It is still 220 V; treat it as live.
2. On the keypad, read **`P1-01`**. An `-F` should read **`0x000B`** (DMCNET).
3. Try to set it to **`0x0000`** (`PT`). `P1-01` is marked `●` — *"not effective until
   re-power"* — so power-cycle and read it back.

If it refuses, reverts, or alarms, **the question is closed.** If it reads back `0000`, go on
to the physical half, which needs no motor and no main power either:

4. Set **`P0-02 = 4`** — *"Input pulse number of pulse command (before the scaling of
   electronic gear ratio)"* (MANUAL p. 4-6). `P0-02 = 6` shows the same thing as a frequency
   in Kpps and is a useful cross-check.
5. Jumper **`VDD (17)` → `PULL HI_S (35)`** and tap a wire repeatedly between
   **`/PULSE (41)`** and **`COM− (45)`**. Each contact closure is a burst of (bouncy) pulses,
   which is all this test needs.
6. Watch the counter.

**A moving counter means the drive is receiving pulses, and this project was wrong.** A
counter that stays at zero however long the tapping continues means there is no pulse path,
and no amount of documentation on either side outranks that.

⚠ This is the whole argument reduced to a number on a keypad, with no motor turning and no
way for either party to be talked out of the result.

⚠ The reason to run it rather than argue: this project has been wrong before by reading one
page confidently (§10.28 and §10.37 of `docs/udp-protocol.md` are both corrections of exactly
that). Four pages agreeing is strong, and the drive itself is stronger.

⚠ There is no wiring or parameter that works around this. The three paths and why each
is closed:

- **DMCNET** is Delta's proprietary motion bus and needs a Delta motion controller. The
  gantry board emits step/dir over open-collector outputs; it has no fieldbus of any kind.
- **PR mode** *is* supported on `-F`, but it selects among stored position registers using
  digital-input bits. A pick-and-place needs arbitrary coordinates, and the board has no way
  to express one.
- **RS-485 on `CN3`** is supported on `-F`, but note 2 on the same page says PR parameters are
  readable and writable by DMCNET only, and in any case nothing in this machine speaks
  Modbus to a drive.

#### Why `-F` was chosen, and why `-L` gives the same thing

⚠ **This was not a careless purchase.** The owner picked `-F` deliberately (2026-09-18):
*"I bought this `F` because it supports a digital scale"* — a linear glass scale closing the
position loop on the axis itself instead of on the motor shaft. On a belt-driven gantry that is
a genuinely good idea, and it is the right instinct for a machine whose whole point is
precision.

⚠ **Revised 2026-09-18: this gantry is ball-screw driven, which shrinks the payoff.** The
dominant error a linear scale corrects on a belt machine — stretch under acceleration and
tooth slip — **does not exist on a preloaded ball screw**. What is left for a scale to catch
is screw lead error (micron-class on a ground screw) and thermal growth. The reasoning behind
the purchase was sound in general; on *this* mechanics the gain is smaller than it would have
been. It remains worth having and it is not worth an unusable drive.

The reasoning is sound and the conclusion does not follow, because **full-closed loop is not
an `-F` feature**:

| | `L` | `U` | `E` | `F` | `M` |
|---|---|---|---|---|---|
| Full-closed loop control (`CN5`) | **O** | **O** | O | O | O |
| Pulse Input | **O** | **O** | X | **X** | O |

MANUAL p. 1-6 marks full-closed loop available on **all five** model types, and the connector
overview on p. 3-4 lists `CN5` explicitly as a connector of "`ASDA-A2-L`, `-M`, `-U`". What
`-F` *uniquely* adds is note 1 on the same page: *"In PR mode, only A2-F supports full-closed
loop control function."* — full-closed loop **in PR mode**.

⚠ And PR mode is the one thing this machine cannot use, because it selects among stored
position registers by DI bits and cannot express an arbitrary coordinate.

⚠⚠ Worse, the parameter that switches the feature on, **`P1-74` (Full-closed Loop Control
of Linear Scale), is listed `Control Mode: PT`** (MANUAL p. 8-85) — the external-pulse
position mode. The feature the `-F` was bought for is configured in exactly the mode the `-F`
does not have.

**So exchanging for `-L` loses nothing that was wanted.** It keeps the linear scale and adds
the pulse input the gantry board needs.

#### What the scale itself has to be (MANUAL p. 3-63, §3.8)

`CN5` is a 9-pin connector taking **differential A / B / Z**:

| pin | signal | | pin | signal |
|---|---|---|---|---|
| 4 | `Opt_A` | | 5 | `Opt_/A` |
| 3 | `Opt_B` | | 2 | `Opt_/B` |
| 9 | `Opt_Z` | | 1 | `Opt_/Z` |
| 8 | `+5V` (300 mA) | | 6, 7 | `GND` |

⚠ The manual's own notes constrain the purchase: *"It only supports AB phase signal and the
encoder of 5V, 300 mA."* So the scale must be a **5 V differential incremental A/B/Z** type.
A 1 Vpp analogue scale will not work, and neither will a serial one (BiSS, EnDat, Fanuc).
Maximum useful resolution is the same 1,280,000 pulse/rev the drive uses internally.

#### ⚠ What a linear scale does and does not do for racking

Closing the loop on the axis removes one *cause* of gantry racking — belt slip or lost motion
on one side, which the motor encoder cannot see. That is a real gain.

⚠ It adds **no detector of the twist itself.** Each Y drive would close its own loop on its
own scale, against its own commanded position; nothing compares Y1's position with Y2's.
A commanded mismatch still racks the gantry and still nothing notices. The residual in
`docs/SAFETY-RESIDUALS.md` is unchanged, and a scale must not be read as retiring it.

#### The exchange

**The drives have to be exchanged for `ASD-A2-0421-L` or `-U`.** That is a purchasing
problem, not an engineering one.

✅ **The motors are correct and stay.** MANUAL p. 1-7 pairs `ECMA-C△0604□S` with
`ASD-A2-0421-□` — same 2.60 A rated / 7.80 A peak on both sides — and the `□` on the drive
is exactly the model-type letter being exchanged. The photographed motor plate also matches
the outgoing Haijie motor on every figure that matters:

| | old `60E7L-M01330` | new `ECMA-C20604RS` |
|---|---|---|
| rated torque | 1.27 N·m | 1.27 N·m |
| rated power | 0.4 kW | 0.4 kW |
| rated current | 2.6 A | 2.6 A |
| speed | — | 3000 r/min |
| frame | 60 mm | 60 mm |

So the mechanical side of this swap is a like-for-like replacement. Only the drive model is
wrong.

⚠ One thing the same table settles regardless: **`STO` is available only on `A2-E`.** None
of the pulse-capable variants has a Safe Torque Off input. So no drive this machine could
plausibly use adds a safety function, and every residual below stands untouched: the E-stop
remains single-channel, cuts the motor power path, has no external device monitoring and no
guard interlock, and **needs a person** — nothing stops this machine automatically.

### ⚠ Three axes, not one — what that changes

`docs/HARDWARE-FINDINGS.md` §3 records three gantry motors, assigned X / Y1 / Y2 by
inference. All three drives and motors are now new, which has consequences the single-axis
version of this entry did not have:

- **The §3 blocking question is definitively reopened.** "Is Y2 slaved to Y1 inside the servo
  drive, or must the controller emit two synchronised pulse trains?" — whatever the answer
  was, it was a setting inside a drive that is no longer fitted. It has to be decided and set
  again, from scratch, on the new hardware.
- ⚠⚠ **Y1 and Y2 must end up with byte-identical gear ratios.** If `P1-44`/`P1-45` differ
  between the two Y drives, the two sides of the gantry travel different distances for the
  same pulse count and **the gantry twists**. §3 already records that *nothing detects
  racking* — no sensor, no software. A mismatched pair of parameters is therefore a
  mechanical-damage path with no alarm on it.
- **Nothing of the old calibration is anchored in hardware any more.** `QsDsumaT9L` was
  confirmed against a capture taken with the old drives on all axes, not one.

### What carries over and what does not

| | old drive | Delta ASD-A2 |
|---|---|---|
| `CN1` | 44-pin, `5#`/`6#`/`7#`/`21#`/`22#` | **50-pin**, different numbering entirely |
| step/dir | open-collector, common positive | open-collector **or** line driver — MANUAL p. 3-45/3-47, wiring options `C3-1`…`C3-4` and `C4-1` |
| encoder | own `CN2` | own `CN2`, 5 conductors — **not** interchangeable |
| power in | `L1 L2` single-phase 220 V | `L1C`/`L2C` control **plus** `R`/`S` main — MANUAL p. 3-5 |

⚠ **No pin from the old drive transfers.** The connectors differ in pin count and family; the
old control cable cannot be plugged in, and its numbering means nothing on the new drive.

### ⚠⚠ The "110 V" on the nameplate is the drive's OUTPUT, not its supply

Raised by the owner on 2026-09-18: *"the servo motor is 110 V, not 220"*. The number is
real and the reading is wrong, and getting this backwards destroys hardware in one
direction and produces a baffling undervoltage fault in the other. Three lines of the
manual settle it:

1. **MANUAL p. 1-3**, the drive nameplate: `INPUT : 200~230V 3PH 50/60Hz 1.86A` /
   `200~230V 1PH 50/60Hz 3.22A`, and on the line below,
   **`OUTPUT : 110V 0-250Hz 2.6A`**. `OUTPUT` is what the drive sends to the motor.
2. **MANUAL p. 1-3**, the *motor* nameplate example `ECMA-C10602ES`: `INPUT: VAC 110`.
   A Delta 220 V-class servo motor's own plate reads 110 V, because the motor is fed from
   the drive, not from the mains.
3. **MANUAL p. 1-7**, the model code: the letter straight after `ECMA-` is the voltage.
   `C = 220V/3,000 rpm`, `E = 220V/2,000`, `F = 220V/1,500`, `G = 220V/1,000`,
   `J/K/L/M = 400V`. **There is no 110 V motor in the family.** `ECMA-`**`C`**`20604RS`
   is therefore a 220 V motor, and the `2` that follows is the *encoder* digit, not a
   voltage.

**MANUAL p. 11-1**, ASDA-A2 220V series: permissible supply `200 to 230 VAC, -15% to 10%`
— a floor of **170 V**. 110 V is not a low-but-tolerable supply; it is below the range.

⚠ **If the workshop mains is 110 V, this drive cannot be fed from it directly.** That needs
a step-up transformer sized for the drive's inrush, not for its 400 W rating.

### Decoding the two model numbers (MANUAL p. 1-6, p. 1-7)

`ASD-A2-`**`04`**`21-F` — `04` = 400 W, `21` = 220 V single-/three-phase, `F` = full-function
(CN1 / CN2 / CN3 as documented here).

`ECMA-`**`C`**`2`**`06`**`04`**`R`**`S`:

| field | value | meaning |
|---|---|---|
| `C` | 220 V / 3,000 rpm | **220 V**, see above |
| `2` | encoder | incremental, **17-bit** — not absolute, so **no battery box is needed** |
| `06` | frame | 60 mm |
| `04` | power | 400 W |
| `R` | shaft | keyway with fixed screw holes, **no brake**, with oil seal |
| `S` | shaft dia. | standard |

The `R` closes open item 3 below: **the new motor has no holding brake.** The gantry axes
are horizontal, so this is a fact rather than a hazard — but it means no `BRKR` output is
required and nothing holds the axis when power drops.

### Wiring, as the manual gives it

**Mains, single-phase (MANUAL p. 3-5, "Wiring Method of Single-phase Power Supply",
for 1.5 kW and below).** The two supply conductors land on **`R` and `S`**; **`T` is left
unconnected**. The same two conductors also feed **`L1C` and `L2C`** (control power),
tapped *upstream* of the main contactor so the control circuit stays alive when the main
power drops. Earth to the drive's ground terminal. Motor `U V W` and its earth to the
motor — phase order matters, and a swapped pair runs away rather than failing safe.

**Encoder, `CN2` (MANUAL p. 3-10).** Five conductors, **straight 1:1** — the manual states
that core 1 at the drive's `CN2` connects to core 1 at the motor's encoder connector:

| pin | signal | wire colour |
|---|---|---|
| 1 | `T+` | white |
| 4 | `T−` | white/red |
| 7 | `DC+5V` | brown |
| 8 | `GND` | blue |
| 9 | shield | — |

Pins 2, 3, 5 and 6 are Reserved. This is a two-wire serial link, not the A/B/Z quadrature
pairs of the old motor, so **the old encoder cable cannot be reused even conductor by
conductor**.

**Step/dir, `CN1` — open-collector NPN using the drive's own 24 V (MANUAL p. 3-45,
option `C3-1`).** ⚠ **This applies only if the drives turn out to be `-L` or `-U`.** On an
`-F` there is nothing to wire here, because it does not accept pulse input at all — see the
model-type finding above, which is the thing to settle first. Given a pulse-capable variant,
`C3-1` is the option that matches the gantry board's outputs as §3 establishes them (common
positive, controller sinks):

| do | pins |
|---|---|
| jumper inside the drive | `VDD (17)` → `PULL HI_S (35)` |
| board's *pulse−* output | → `/PULSE (41)` |
| board's *direction−* output | → `/SIGN (37)` |
| board's signal ground | → `COM− (45)` |
| servo-on | `DI1 SON (9)` → `COM− (45)`, with `VDD (17)` → `COM+ (11)` |

`PULSE (43)` and `SIGN (36)` stay **unconnected** in this option. Screened cable, screen
landed at the drive.

⚠ **Open-collector caps the pulse rate at 200 kpps** (MANUAL p. 11-1); line driver would give
500 kpps but needs a differential source the gantry board does not have. At the migrated
scale of 100 pulses/mm that ceiling is 2 m/s, so it does not bind — but it is a ceiling this
project did not previously have.

⚠ **`DI6 (32)`, `DI7 (31)` and `DI8 (30)` default to `NL`, `PL` and `EMGS`, and all three are
contact-B: an *open* input is an alarm** (MANUAL p. 3-39, p. 5-2). On this machine the limit
switches are read by the gantry controller board, not by the drive, so those three inputs
have nothing to drive them. Either wire them closed to `COM−` or set
**`P2-15 = P2-16 = P2-17 = 0`**. A drive that alarms the moment it is powered is the
expected symptom if neither is done.

⚠⚠ Disabling `P2-17` disables the drive's own `EMGS` input. That is **not** a safety
downgrade here only because this machine never used it: the E-stop cuts the motor power
path directly, ahead of the drive (`docs/SAFETY-RESIDUALS.md`). It remains single-channel,
with no external device monitoring and no guard interlock, and **it needs a person** —
nothing stops this machine automatically. Fitting a drive that *has* an `EMGS` input and
then switching it off should be a recorded decision, not a commissioning shortcut.

**Command type (MANUAL p. 8-37).** `P1-00` defaults to `0x0002` = *pulse + symbol*, i.e.
pulse/direction. That is already what the gantry board emits; no change needed. Confirm
`P1-01` is the `PT` position mode before trusting it. (Same caveat: `P1-00` is meaningless on
an `-F`.)

**The rest of the model code (MANUAL p. 1-5).** `ASD-A2-`**`04`**`21-F`: `04` = 400 W,
**`21` = 220 V single phase** — so the single-phase mains wiring above is the documented one
for this part, not a simplification of a three-phase drawing.

### ⚠ The calibration consequence, which is the part that touches this project

`QsDsumaT9L = 100 pulses/mm` for X was confirmed against a **live capture taken with the old
drive**. Pulses-per-millimetre is set by the drive's **electronic gear ratio**, a parameter on
the new drive — so the confirmed figure is now a property of hardware that is no longer
fitted.

The cheap fix is to make the new drive match rather than to re-derive everything:

> Set the Delta's electronic gear ratio so that **100 pulses = 1 mm** still holds.

Then `QsDsumaT9L`, the initial stop position, the feeder coordinates and the nozzle offsets
all stay valid and nothing needs re-measuring. ⚠ Verify with a ruler afterwards (the console's
scale check) — a gear ratio that is right in arithmetic and wrong in the drive is not visible
from the host.

**The arithmetic (MANUAL §7.6; `P1-44` / `P1-45` at p. 8-69).** The ASDA-A2's internal
encoder unit is **1,280,000 pulse/rev, fixed**, whatever the motor's own encoder bit depth.
The gear ratio maps commanded pulses onto it, and the manual states the ratio is the same in
`PT` and `PR` modes:

```
P1-44 (numerator)     1280000
─────────────────  =  ───────      P = input pulses the host must send for one motor turn
P1-45 (denominator)      P
```

With `L` = the millimetres the axis travels per motor revolution (pulley pitch diameter ×
π, straight off the belt — it is **not** in any file we hold), the target is

```
P = 100 × L        →      P1-44 / P1-45  =  1280000 / (100 × L)
```

⚠ **`L` is the one number this calculation needs and the one number nobody has measured.**
It is measurable in a minute with the motor uncoupled or unpowered: mark the belt and the
pulley, turn the shaft exactly one revolution by hand, measure how far the carriage moved.
Until `L` is known the ratio cannot be set, and until the ratio is set the axis moves on a
scale this project cannot vouch for.

The factory defaults are `P1-44 = 128`, `P1-45 = 10` — a ratio of 12.8, i.e. **100,000
pulses per motor revolution**. Against a plausible `L` of 60–100 mm/rev that is roughly a
thousand times finer than the 100 pulses/mm this machine's coordinates assume, so an axis
left on defaults will crawl rather than run away.

⚠ The manual's own warning on `P1-45` is worth quoting verbatim: *"If the setting is wrong,
the servo motor will easily have sudden unintended acceleration."* The error in the other
direction is not slow — it is a gantry accelerating into a hard stop, on a machine where
**neither board enforces a travel limit** (`SafetyResidual::NoControllerSideTravelLimit`)
and nothing stops it automatically. Set this parameter with the belt off the axis, or with
someone's hand on the E-stop, which on this machine is the only thing that stops it, is
single-channel, has no external device monitoring and no guard interlock, and **needs a
person**.

⚠ Until that is done and verified, the axis moves on a scale this project cannot vouch for,
and **neither board enforces a travel limit** (`SafetyResidual::NoControllerSideTravelLimit`).

### Open

1. ~~Is the drive really `-F`?~~ **Answered 2026-09-18 from the labels: yes**, on two
   separately photographed units (`A20421FW17210675` v01.747, and `A20421FW15205138` v01.746).
   The drives are unusable on this machine and must be exchanged for `-L` or `-U`, which keeps
   the linear-scale capability they were bought for. **This is the blocking item for the whole
   gantry.**
2. ~~Which axis was replaced.~~ **Answered 2026-09-18: all three — X, Y1 and Y2.**
3. ⚠ **Which voltage option** the old control wiring used — 5 V (pins 5 & 6) or 24 V (pin 7).

   The board photograph narrows this and does not close it. Each axis header carries
   **4 conductors**, and on the old drive's `CN1` the **5 V** option needs exactly four
   (`5# 5V+`, `6# 5V+`, `21# 脉冲-`, `22# 方向-`) where the **24 V** option needs three
   (`7# 24V+`, `21#`, `22#`). That is a fit, not a proof — the fourth conductor could be an
   enable or an alarm return.

   ⚠⚠ **It matters, and it is the next problem after the drive exchange.** Every
   open-collector option on the A2 (`C3-1`…`C3-4`) is **24 V**; the only 5 V option, `C4-1`,
   is line-driver and needs a differential source the gantry board does not have. So if the
   board's outputs really are 5 V parts, a `-L` drive still cannot simply be wired to them:
   pulling a 5 V transistor up to the drive's 24 V `VDD` is how you destroy it.

   **Measure before buying anything.** Machine powered, axis idle, meter from each of the four
   conductors at the `X 軴` header to board ground: a conductor sitting near 5 V is the 5 V
   common, near 24 V is the 24 V common. ✓ With the cables cut at the drive end the board pads
   are more accessible than before, not less.

   ⚠ **Softening an earlier over-caution in this document.** It said "do not improvise a
   resistor network … it gets solved as its own problem", which reads as though a 5 V answer
   were a dead end. It is not, and the distinction matters:

   - ❌ A **resistor divider** on a 100 kpps pulse line is genuinely bad — it degrades edge
     speed, adds no isolation, and turns a timing problem into a noise problem.
   - ✅ An **off-the-shelf opto-isolated 5 V → 24 V signal converter** (DIN-rail, sold for
     exactly this job) is **ordinary industrial practice**, cheap, and is what an integrator
     fits without a second thought.

   ⚠ Also worth noting rather than acting on: the spec table (p. 11-1) lists the
   open-collector input as **"24V (Max.)"** and **"< 25 mA"** — both *maxima*, not
   requirements. Feeding `PULL HI` from 5 V would put roughly 3.6 mA through the internal
   1 kΩ + 51 Ω into the opto, which is low but not obviously out of range. **That is a
   question for Delta or for a bench test, not something to assume** — the manual only ever
   draws 24 V there.

   So a 5 V result costs **one small module per axis**, not a redesign. Neither answer is a
   dead end, and the measurement is what turns a purchase into a decision.
4. ~~Whether the new motor's `RS` suffix includes a holding brake.~~ **Answered 2026-09-18
   from the manual: `R` = no brake, with oil seal.** Whether the *old* motors had one is still
   unrecorded.
5. **`Y2` slaved to `Y1`, or two synchronised pulse trains?** — **two**, per the two separate
   headers (§3). ⚠ Remaining: confirm with an ohmmeter that the two headers are not the same
   net, and note that Y1 and Y2 must still end up with **identical** gear ratios or the gantry
   racks, with nothing detecting it.
6. **`L`, the travel per motor revolution** — see the gear-ratio arithmetic above. Needed
   **per axis**, so two or three measurements, not one. ⚠ On a ball screw `L` is
   *screw lead × belt reduction*, two unknowns rather than one — but the measurement is
   unchanged and measures the whole chain at once, so it does not need either factor
   separately.
7. **Is the workshop supply 220 V or 110 V?** Raised by the owner's 2026-09-18 message. The
   drive's floor is 170 V; on a 110 V supply a step-up transformer is mandatory — and sized
   for three drives, not one. Settled by a meter across the incoming pair, not by the
   nameplates.

## ⚖ 7. The fork: new Delta drives, or keep the `PS100` — 2026-09-20 (owner)

The owner put the choice plainly: *"either I buy new Delta drives and use the Delta motors, or
we get this system running somehow with the `PS100`."* Both are viable. This section records
what actually separates them, because most of the obvious arguments turn out not to.

### ✗ Three things that look decisive and are not

- **Precision.** ⚠ The servo replacement was undertaken for precision (§3c), and §3c's own
  conclusion is that the servos were almost certainly not the cause: the host commands
  `100 pulses/mm`, a **10 µm step**, while a 2500 ppr encoder already resolved ~1 µm at the
  screw — ten times finer than anything the machine can ask for. The leading suspect is the
  vendor firmware's software-toggled step generation (`FIRMWARE-FINDINGS.md` Finding 3), and
  **the new motion controller removes that suspect on either path.** Precision is therefore
  not an argument for Delta. It was the original reason for all of this, and it does not
  survive contact with the arithmetic.
- **Motor quality.** §6's table puts `60E7L-M01330` and `ECMA-C20604RS` at the same 1.27 N·m,
  0.4 kW, 2.6 A, 60 mm frame. Like for like.
- **Sunk cost on the Delta hardware.** The motors and the `-F` drives are already bought. That
  money is spent whichever path is taken; it argues for neither. What *does* count is the
  **marginal** cost from here, below.

### ✓ Three things that genuinely separate them

**1. ⚠⚠ Racking detection — the project's standing safety residual.**

`SAFETY-RESIDUALS.md` records, hardened 2026-09-20, that gantry racking is **undetectable with
the `PS100` drives fitted**: `CN1` returns only `OZ±`, one pulse per revolution, ≈10 mm of
travel at a 10 mm lead against a bound near 0.5 mm. Nothing compares Y1's position against
Y2's, and nothing can be made to.

⚠ **If the Delta `A2` `CN1` carries a line-driver encoder output (`OA`/`/OA`, `OB`/`/OB`,
`OZ`/`/OZ`), Path A can close that residual** — the two Y encoder outputs go to two of the
`ZMC`'s `EA±`/`EB±`/`EZ±` inputs, and the host compares them every cycle. That is not a
convenience; it is the one standing safety item on this machine that a purchase could retire.

⚠ **Unverified, and it decides the fork.** This project has not read that pin block. The
owner's manual settles it in one page — the `CN1` pin table around **p. 3-34**, the same page
already cited here for `PULSE 43` / `SIGN 36`. **Look for `OA`, `OB`, `OZ` and their
complements.** Present → Path A retires a safety residual. Absent → both paths are equally
blind and this argument disappears.

**2. Documentation, which is this project's currency.**

`MOTION-CONTROLLER-SELECTION.md` carries the rule *no manual, no purchase*, paid for four
times. The Delta `A2` manual is **in hand** and has already settled the `-F` question, the
model matrix, `CN5`, the supply voltage and the motor pairing — each cited to a page. The
`PS100` manual was hard to obtain, comes from a small maker, and on the one question asked of
it today (**does a differential input state its current draw?**) it is silent. Over the life of
this machine that asymmetry compounds.

**3. The linear-scale option (`CN5`), available on `-L`/`-U` and absent on the `PS100`.**

⚠ Worth less here than it first appeared: §6 records that the gantry is **ball-screw driven**,
and belt stretch and tooth slip — the errors a scale corrects — are largely absent on a screw.
⚠ And §6 is explicit that a scale **adds no detector of the twist itself**. Counted as a real
but modest gain, not as a racking answer.

### ⛔ What is ruled out either way

**Do not mix.** Running `X` on one drive family and `Y1`/`Y2` on another, or `Y1` on a `PS100`
and `Y2` on a Delta, is a mechanical-damage path: §6 already requires that the two Y drives
behave **identically**, and ⚠ **nothing detects racking**. Whichever path is taken, all three
gantry drives are the same model.

### The question that actually decides it

**Can the three `ASD-A2-0421-F` be exchanged for `-L` or `-U`?** This has been open since
2026-09-18 and has not been reported closed.

| | marginal cost from here | racking | manual |
|---|---|---|---|
| **A, exchange possible** | the exchange fee | ⚠ possibly closable — check p. 3-34 | ✓ in hand |
| **A, exchange refused** | **three** new drives | ⚠ possibly closable | ✓ in hand |
| **B, keep `PS100`** | **one** drive — the dead `X` (§3f) | ⛔ permanently open | ⚠ thin |

⚠ Note the asymmetry that the sunk-cost framing hides: if the exchange is possible, Path A's
marginal cost may be **lower** than Path B's, because Path B still has to buy a `PS100-40` to
replace the drive that §3f proved faulty. The fork is not "spend more for better" in that case
— it is strictly better for less.

**Recommendation: settle the exchange question first; it decides the fork on its own.**
Exchange possible → Path A. Exchange refused → Path B, buy one `PS100-40`, and accept that
the racking residual is closed off permanently rather than merely unaddressed. ⚠ Either way
the motion controller is bought and the `PS100-40` replacement is **not** wasted on Path A —
it is the spare that lets the machine keep running while a drive is out.

⚠ **The residuals are untouched by this decision.** `SafetyResidual::AS_BUILT` still records
single-channel safety wiring, no external device monitoring, no guard interlock, and an E-stop
that **needs a person** — nothing stops this machine automatically. No drive on either path
adds a safety function: §6 records that `STO` exists only on `A2-E`, which cannot take pulses.

### ✓ Decided 2026-09-20: the exchange is refused, so Path B — conditionally

Owner: *"they won't exchange it. Tomorrow let's test these same old Chinese drives we have; if
they don't work, then I'll buy `-L`."*

That closes the question §7 said would decide the fork, and it decides it for **Path B**:
keep the `PS100`. The sequencing the owner adds — test before buying — is right, and cheap:
Part B of `SERVO-CHECK-WORKSHEET.md` needs **a meter and the drives' own front panels**, no
controller, no purchase.

⚠⚠ **One trap, and it would cost three drives.** The `X` drive is **already known faulty**
(§3f: it alarms `Er-4` with `CN1` physically disconnected, which alarm 4's own first row
attributes to a circuit-board fault). If tomorrow's test is "wire up the old board and jog all
three", `X` fails **whatever the state of the other two**, and reading that as *"the `PS100`
system doesn't work, buy Delta"* would be buying three drives to replace one dead unit.

**So `X` is excluded from tomorrow's test by prior knowledge, not by hope.** The test runs on
`Y1` and `Y2`, and the question it answers is narrow and exactly the right one:

> Is the `PS100` family sound, with one dead unit — or is the whole set at the end of its life?

| tomorrow's result on `Y1` **and** `Y2` (test B2) | reading | action |
|---|---|---|
| **both hold rigid** | one dead unit, family sound | ✓ **Path B.** Buy one `PS100-40`. |
| **either buzzes, drifts or alarms** | not one unit — the set | ⛔ **Path A.** Three `ASD-A2-0421-L`. |

⚠ `Er-4`'s motion row ("motor does not turn or reverses") points at the **encoder**, and §3f
recorded the counter-rotation the drives themselves reported (`r 190` / `r -190`). A buzz or a
drift on a `Y` drive is therefore not automatically a dead drive — it can be `PA15`
(pulse-direction invert) or commutation. ⚠ **Do not convert a direction problem into a
purchase.** Read the alarm code, and use `PA15` before concluding anything.

⚠ **Consequences of choosing Path B, stated so they are not discovered later:**

- **Gantry racking is now permanently undetectable on this machine**, not merely unaddressed.
  `CN1` gives `OZ±` only. `SAFETY-RESIDUALS.md` already says so; Path B is the decision that
  makes it permanent, and it is recorded here as a decision rather than an omission.
- **No linear-scale option.** `CN5` is a Delta connector.
- **Drive-level gantry is out**, per §7 above. The gantry is the shared pulse train, with the
  `ZMC`'s electronic cam as the fallback.
- ⚠ **The `PS100` manual is thin where it matters.** It does not state a differential input
  current for `PULS±`/`SIGN±`, which is exactly the figure the fan-out question needs.

✓ **And one thing Path B gains that Path A would not have:** `CN1` carries **RS485 / Modbus
RTU** (`RSA` 26, `RSB` 10). The host can read each drive's alarm code and position **directly**
instead of photographing a seven-segment display — which is precisely the blindness this
week's debugging ran into. Not a substitute for racking detection (the poll rate is nowhere
near a safety loop), but a real diagnostic gain, and it costs a USB-RS485 adapter.


## ✓ 8. The fork resolved, and the `PS100` parameter set read out — 2026-09-26 (owner)

### 8.1 The owner took Path B, and bought from the machine's own factory

Owner, at the bench: *"شبیه همون قبلی‌ها از خود کارخونه خریدم"* — *"I bought ones like the
previous drives, from the factory itself."* And separately: *"ZMC رو خارج کردم وصلش کردم به برد
کارخونه"* — the `ZMC304X-1` has been removed and the drives wired back to the **vendor gantry
board** at `192.168.1.116:1000`.

So §7's fork is closed, and closed further than Path B described: not only `PS100` drives, but
the **original vendor board** as the pulse source. Both changes are logged in
`docs/SAFETY-RESIDUALS.md` (2026-09-26) ahead of this section, per the standing rule.

✓ **The Delta `-F` blocker is retired.** PR #17's headline finding — that `ASD-A2-0421-F` has
no pulse input, supported by four independent manual citations — was correct about the Delta
hardware and is **moot**, because that hardware is not fitted. The finding is kept on the
record rather than deleted: it is why the exchange happened.

⚠ **Path B's consequences, listed in §7, are now live rather than hypothetical:** gantry
racking is permanently undetectable, there is no linear-scale option, and drive-level gantry
coordination is out. None of that was softened by the purchase; it was chosen.

⚠⚠ **And the 5 V question was answered by connecting, not by measuring.**
`docs/MOTION-CONTROLLER-SELECTION.md` §4.4.3 records that `PS100`'s `PULS±`/`SIGN±` inputs are
**destroyed above 5 V**. "What does the vendor board emit at its pulse headers?" was open
before the `ZMC` was fitted and was still open when the drives were wired back to that board.
That is a one-way test, and it has already been taken.

### 8.2 The manual, read properly — §6.4 monitor pages (p. 50)

⚠ **Correcting a diagnosis made in this session.** The owner photographed three drive displays
reading `F-5Fd`, which is `P-SPd` once the seven-segment glyphs are resolved (`P` and `F`
differ by one segment; `5` and `S` are the same glyph). It was read here as *"the drive is in
speed mode"*. **That was wrong.**

§6.4 (p. 50) lists `P-SPd` as **entry #1 of the 监视方式 monitor list** — motor speed — and
`PA3` (`初始显示状态`, range 0–25) has factory default `0` = `显示电机转速`. A drive showing
`P-SPd` is sitting on its **default monitor page** and says nothing whatsoever about control
mode.

The pages that do say something, all reached from the `dP-` top-level menu:

| page | reads | decisive value |
|---|---|---|
| `P-Cnt` | `当前控制方式` | `Cnt 0` = **位置控制方式**, position mode |
| `P-CPo` | `位置指令` — accumulated **command pulses** | moves ⇒ the board's pulses arrive |
| `P-EPo` | `位置偏差` — following error | the quantity whose overflow is `Er-4` |
| `P-Err` | alarm number | e.g. `Err 4` |
| `P- rn` | main-circuit state | `rn-on` running · **`rn-CH` charged but servo not enabled** · `rn-oF` not charged · `rn-Er` alarm |
| `P- In` / `P-oUt` | `输入端子` / `输出端子` state | which `DI`/`DO` are actually asserted |
| `P-UdC` | bus voltage | settles the 110 V / 220 V supply question at the drive |

✓ **`P-CPo` is the free decisive test.** Sit on it and command a jog from the vendor board: the
counter moves and the fault is drive configuration; it does not and the fault is wiring or the
board. One observation halves the search space, with no motion and no risk.

✓ **`P- In` answers the `SON` question directly** — it shows the input terminals' live state,
so "is the enable input actually asserted?" is readable rather than inferred.

### 8.3 The parameters that matter, with manual page numbers

From §7.1 (`PA` group, pp. 53–69) and §7.2 (`P3` group, pp. 70–72).

**Control mode and pulse interpretation**

| # | name | range | default | note |
|---|---|---|---|---|
| `PA4` | `控制方式选择` | 0–6 | **`0`** | 0 位置 · 1 速度 · 2 转矩 · 3 位置/速度 · 4 位置/转矩 · 5 速度/转矩 · 6 编码器调零 |
| `PA14` | `位置指令脉冲输入方式` | 0–3 | **`0`** | 0 脉冲+方向 · 1 CCW/CW · 2 A/B 正交 · 3 内部位置 |
| `PA15` | `指令脉冲方向取反` | 0–1 | `0` | the documented way to reverse an axis **without rewiring** |
| `PA59` | `指令脉冲有效沿` | 0–1 | `0` | 0 rising · 1 falling |
| `PA80` | `指令方向信号有效电平` | 0–1 | `0` | 0 high = forward |
| `PA81`/`PA82` | `PULS`/`SIGN` 信号滤波 | 0–15 | `4` | default caps input at **500 kHz**; higher values lower the ceiling |

⚠ `PA14` must match what the vendor board emits. The board drives three pulse headers
(X / Y1 / Y2, confirmed from silkscreen in §3), and nothing in our record states which of the
three forms it uses. `P-CPo` under a known commanded distance settles it.

**Scale — and where `100 pulses/mm` now lives**

| # | name | range | default |
|---|---|---|---|
| `PA11` | `电机每旋转1圈的指令脉冲数` | 0–30000 | **`10000`** |
| `PA12` | `位置指令脉冲电子齿轮第一分子` | 0–32767 | `0` |
| `PA13` | `位置指令脉冲电子齿轮分母` | 1–32767 | `10000` |
| `PA77`/`PA78`/`PA79` | 第二/三/四分子 | 0–32767 | `0` |

The manual states the relation directly (p. 56): `P×G = N×C×4`, where `P` is input pulses, `G`
the gear ratio, `N` motor revolutions, and **`C = 2500` lines** for this system — so 10000
encoder counts per revolution. `PA11` is a shortcut for the common case: set it, and one motor
revolution takes exactly that many command pulses. **`PA12`/`PA13` are active only when
`PA11 = 0`.** The four numerators are switched at runtime by the `Gear1`/`Gear2` `DI` inputs.

⚠ **So the project's `100 pulses/mm` is now a claim about `PA11`.** At the default `PA11 =
10000`, one motor revolution is 10000 command pulses; for that to be 100 pulses/mm the chain
must advance **100 mm per motor revolution**. §3 (owner-corrected 2026-09-18) has the chain as
*motor → timing belt reduction → ball screw*, and a 10 mm lead at 1:1 gives 10 mm/rev, not 100.
**The two do not reconcile at the default.** Either the belt reduction is a step-up of about
10:1, or `PA11` is not at its default on these drives, or the migrated `100 pulses/mm` does not
hold on this drive set.

⚠⚠ **This is not resolvable from documents and must be measured with a ruler**: command a known
pulse count, measure the travel. Until then every migrated coordinate — feeder positions,
nozzle offsets, the initial stop position — is expressed in a unit this project cannot vouch
for. That statement has been in `CLAUDE.md` since the drive swap; the parameter it now attaches
to is `PA11`.

⚠⚠ **`Y1` and `Y2` must carry byte-identical values** for whichever of `PA11` / `PA12`+`PA13`
is in use. Nothing on this machine detects racking (§3).

**Enable, limits, and following error**

| # | name | range | default | note |
|---|---|---|---|---|
| `PA53` | `伺服强制使能` | 0–1 | `0` | 0 = `SON` from `DI` · **1 = software force enable** |
| `PA20` | `驱动禁止输入无效` | 0–1 | **`1`** | `1` = `CWL`/`CCWL` inputs **ignored**. At `0` with the limit inputs unwired, the drive refuses to move and raises a drive-inhibit alarm |
| `PA83` | `CWL,CCWL 方向禁止的方式` | 0–1 | `0` | 0 = clamp that direction's torque to zero · 1 = block that direction's pulses |
| `PA17` | `位置超差范围检测` | 0–30000 (×100 pulses) | `6000` | overflow ⇒ **`Er-4` 位置超差** |
| `PA18` | `位置超差错误无效` | 0–1 | `0` | `1` disables the `Er-4` check — ⚠ disables a **detector**, not a cause |
| `PA16` | `定位完成范围` | 0–30000 | `130` | drives the `COIN` output |
| `PA55` | `输入端子有效电平控制字` | 0000–1111 | `0000` | per-input inversion, bit order `DI4 DI3 DI2 DI1` |

⚠ **`PA20`'s default of `1` means the drive's own travel limits are off as shipped.** Combined
with `NoControllerSideTravelLimit` — neither controller enforces a travel limit — an as-shipped
`PS100` on this machine has **hardware travel limits disabled at both ends of the chain**.
Recorded in `SAFETY-RESIDUALS.md` 2026-09-26.

**`DI` assignment — `P3` group (pp. 70–72)**

| # | terminal | default | function |
|---|---|---|---|
| `P3-0` | `DI1` | `1` | **`SON` 伺服使能** — OFF ⇒ drive not enabled, motor not energised |
| `P3-1` | `DI2` | `2` | `ARST` 报警清除 — clears on the **OFF→ON rising edge**, and only some alarms |
| `P3-2` | `DI3` | `3` | `CCWL` 正转驱动禁止 |
| `P3-3` | `DI4` | `4` | `CWL` 反转驱动禁止 |

⚠ The manual states on p. 70: **`输入端子默认低电平有效`** — the input terminals are
**active-low by default**. `PA55` inverts them per terminal. This is the most likely thing to
differ between a factory-fresh drive and the tuned units it replaced, and it is directly
observable on the `P- In` monitor page rather than needing to be reasoned about.

**Factory reset (p. 52, §6.7)** — for a drive that was mis-set during commissioning: with the
motor connected and powered, set `PA0 = 385` (the model-code password; `315` is the user
password), then `PA1 = DEF-`, long-press `SET` for 5 s, and power-cycle. ⚠ This also discards
any tuned value the factory shipped, so it is the step taken **after** reading the parameters
out, not before.

### 8.4 ✓ Modbus RTU is in the parameter table, which upgrades §7's closing note

§7 noted `CN1` carries RS485 (`RSA` 26, `RSB` 10) as a diagnostic gain. The parameter group
confirms the protocol side is implemented, not merely wired:

| # | name | range | default |
|---|---|---|---|
| `PA71` | `MODBUS 从机地址` | 1–254 | `1` |
| `PA72` | `MODBUS 通信波特率` | 48–1152 (×100) | `96` = 9600 |
| `PA73` | `MODBUS 通讯协议选择` | 0–3 | `0` = 8,N,2 RTU |
| `PA74` | `通讯信号错误处理` | 0–1 | `0` = continue running |
| `PA104` | `RS 输出功能选择` | 0–1 | `0` = RS485 available |

✓ **Each drive can report its own alarm code, position, following error and enable state over
Modbus**, instead of being photographed. That is precisely the blindness this session's
debugging ran into.

⚠ **`PA71` defaults to `1` on every drive.** Three drives on one bus need three distinct slave
addresses set before anything can be polled, and all three ship identical.

⚠ This is a **diagnostic** channel, not a safety one. At 9600 baud it is nowhere near a control
loop, and it does not give racking detection. `SafetyResidual::AS_BUILT` is unchanged.

### 8.5 The diagnostic order, as given to the owner

1. `P- rn` — alarmed, or charged-but-not-enabled (`rn-CH`)?
2. `P-Err` — which alarm, if any.
3. `P-Cnt` — must read `Cnt 0`.
4. `P- In` — is `SON` on `DI1` actually asserted?
5. **`P-CPo` while the vendor board jogs** — do the pulses arrive at all?
6. `PA4` = 0, `PA14` = 0, `PA20` = 1 — the three settings that silently prevent motion.
7. ⚠ `PA53 = 1` as a **bench test only**, with a hand on the E-stop, set back to `0` afterwards.
   It energises a gantry servo outside every interlock this machine has — see
   `SAFETY-RESIDUALS.md` 2026-09-26.
8. Ruler on the `PA11` question (§8.3). Nothing migrated is trustworthy until this is done.

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person** — nothing
stops this machine automatically except software that may itself have failed. The `PS100` has
no `STO`; §7's finding that no drive this machine can use adds a safety function holds
unchanged, now by a different route.


## ⚖ 9. The `-F` → `-L` exchange — 2026-09-26 (owner decision, in progress)

Owner: *"بله دارم `-F` رو با `-L` تعویض می‌کنم."* The three `ASD-A2-0421-F` drives are going
back and `-L` units are coming. Logged in `docs/SAFETY-RESIDUALS.md` (2026-09-26, later entry)
ahead of this section, per the standing rule.

⚠ **Status: decided, not fitted.** §8.1 still describes the machine as it stands — `PS100`
drives, vendor gantry board. This section records what the exchange changes and what it does
not, so the two are not conflated while both drive sets are in play.

✓ **The exchange is correct on its own merits and needs no further argument.** §6.2's finding
stands: an `-F` is the DMCNET model, has no pulse input on `CN1`, and cannot be commanded by
anything this machine has. Four independent citations, none rebutted.

### ⚠⚠ 9.1 The racking argument for Delta is void on the present topology

§7 put three things forward as genuinely separating Delta from the `PS100`, and ranked
**racking detection** first — the one standing safety item on this machine that a purchase
could retire. Its mechanism was explicit:

> the two Y encoder outputs go to two of the `ZMC`'s `EA±`/`EB±`/`EZ±` inputs, and the host
> compares them every cycle

Those inputs are the **`ZMC304X-1`'s** — `MOTION-CONTROLLER-SELECTION.md` §11 records them on
the DB26 at pins 4/5/6 (`EA−`/`EB−`/`EZ−`) and 17/18/19 (`EA+`/`EB+`/`EZ+`). The `ZMC` was
**removed on 2026-09-26** (§8.1) and the drives wired back to the vendor gantry board.

**The vendor gantry board has no encoder inputs of any kind.** It emits three pulse trains
(X / Y1 / Y2, confirmed from silkscreen in §3) and reads limit switches. Nothing on it accepts
a quadrature pair.

⚠ So a `-L` drive's `OA`/`OB`/`OZ` outputs currently have **nowhere to land**. The exchange
does not close the racking residual. It restores the *possibility* of closing it, conditional
on the `ZMC` returning to the loop — a decision that has not been taken, and that was taken
the other way this week.

⚠⚠ **`Y1` and `Y2` must still carry byte-identical gear ratios** — `P1-44`/`P1-45` on the
Delta, `PA11` (or `PA12`/`PA13`) on the `PS100`. A mismatch twists the gantry and nothing
reports it. That requirement is topology-independent and survives every option here.

### 9.2 The two drive sets, and the question that is now open

The machine now has, or will shortly have, **two complete sets of gantry drives**: three
`PS100` bought from the machine's own factory (§8.1), and three Delta `-L` on exchange. The
motors are `ECMA-C20604RS` for the Delta and the `PS100`'s own for the other, and §6's table
puts the two motor families at the same 1.27 N·m / 0.4 kW / 60 mm frame.

⚠ **Which set is fitted is not recorded here, because it has not been stated.** Both paths are
live in the documentation and neither has been retired. The consequences differ enough that
guessing would be worse than leaving it open:

| | `PS100` + vendor board (as built today) | Delta `-L` + vendor board | Delta `-L` + `ZMC` |
|---|---|---|---|
| takes pulses from the vendor board | ✓ | ✓ | n/a |
| scale parameter | `PA11` / `PA12`+`PA13` | `P1-44` / `P1-45` | `P1-44` / `P1-45` |
| encoder feedback to host | ✗ | ✗ — board has no input | ✓ `EA±`/`EB±`/`EZ±` |
| **racking detectable** | ✗ | ✗ | ⚠ possible, unproven |
| linear scale (`CN5`) | ✗ | ✓ available | ✓ available |
| Modbus diagnostics | ✓ `PA71`–`PA74` | ✓ series RS485 | ✓ |
| manual quality | thin | ✓ in hand, four questions already settled | ✓ |

### ⚠ 9.3 One measurement moves from open to blocking

§8.1 records that the 5 V question was **answered by connecting rather than by measuring** when
the `PS100`s went onto the vendor board. For the Delta that same unmeasured number decides the
wiring rather than merely risking it:

- `PS100`'s `PULS±`/`SIGN±` are destroyed above 5 V (`MOTION-CONTROLLER-SELECTION.md` §4.4.3).
- Delta's `PULL HI` is drawn from **24 V** throughout the manual. The spec table's "24V (Max.)"
  and "< 25 mA" are *maxima*, not requirements — 5 V into the internal 1 kΩ + 51 Ω gives
  roughly 3.6 mA, low but not obviously out of range. ⚠ **That is a question for a bench test,
  not an assumption**; the manual only ever draws 24 V there.

**Measure at the board's pulse headers before wiring the Delta drives.** One reading serves
both paths, and it is the same reading §6 has been asking for since 2026-09-18.

### ⚠ 9.4 Two hazards that arrive with the Delta and not with the `PS100`

Both already in §3; repeated because they are live the moment a Delta drive is powered:

- **`DI6 (32)` `NL`, `DI7 (31)` `PL`, `DI8 (30)` `EMGS` are contact-B** — an *open* input is an
  alarm (MANUAL p. 3-39, p. 5-2). This machine's limit switches are read by the gantry board,
  so all three float and the drive alarms at power-up. Either tie them to `COM− (45)` or set
  `P2-15 = P2-16 = P2-17 = 0`.
- ⚠⚠ **Zeroing `P2-17` disables the drive's own `EMGS` input.** Not a safety downgrade here
  only because this machine never used it — the E-stop cuts the motor power path ahead of the
  drive. It is a **recorded decision**, not a commissioning shortcut.

### 9.5 `CN1` / `CN2` pin numbers — what is held and what is not

Asked for by the owner 2026-09-26. Collected here so it is in one place rather than spread
across §3 and §6.

**`CN1`, pulse and direction (MANUAL p. 3-34)**

| pin | signal |
|---|---|
| 43 | `PULSE` |
| 41 | `/PULSE` |
| 36 | `SIGN` |
| 37 | `/SIGN` |
| 38 | `HPULSE` |
| 46 | `HSIGN` |
| 35 | `PULL HI_S` |

**`CN1`, supply and common (MANUAL p. 3-74)** — `VDD` 17, `COM+` 11, `COM−` 45 / 47 / 49.

**`CN1`, digital inputs (MANUAL p. 3-39, p. 3-45, p. 5-2)** — `DI1` 9 (`SON` by default),
`DI6` 32 (`NL`), `DI7` 31 (`PL`), `DI8` 30 (`EMGS`).

**`CN2`, encoder (MANUAL p. 3-10)** — five conductors, straight 1:1, core 1 to core 1:

| pin | signal | colour |
|---|---|---|
| 1 | `T+` | white |
| 4 | `T−` | white/red |
| 7 | `DC +5V` | brown |
| 8 | `GND` | blue |
| 9 | shield | — |

Pins 2, 3, 5, 6 Reserved. ⚠ A two-wire serial link, not the `A`/`B`/`Z` quadrature pairs of
the old motor — **the old encoder cable cannot be reused even conductor by conductor.**

⚠⚠ **Not held: the `OA` / `/OA` / `OB` / `/OB` / `OZ` / `/OZ` / `OCZ` pin numbers.** §3.12.5's
`CN1` block (p. 3-74) confirms those signals **exist** on `CN1`; their pin numbers have never
been read out of p. 3-34 into this repo, and the owner's Delta manual is **no longer on the
session container** (only the `PS100` and `ZMC304X` PDFs survive).

⚠ **They are deliberately not filled in from general knowledge of the series.** §6.2 records
the seller giving pin numbers twice, calling them "exactly the pins I gave you before", with
the two messages contradicting each other on pins 43 and 36 and all four `PULSE`/`SIGN`
assignments inverted relative to the manual. A guessed pin number on a pulse input destroys
hardware. **Re-read p. 3-34 before anything is wired to those pins.**

### 9.6 The wiring recipe, for when the drives arrive

From §3, MANUAL option `C3-1` (p. 3-45) — open-collector NPN using the drive's own 24 V, which
matches the gantry board's outputs as §3 establishes them (common positive, controller sinks):

| do | pins |
|---|---|
| jumper inside the drive | `VDD (17)` → `PULL HI_S (35)` |
| board's *pulse−* output | → `/PULSE (41)` |
| board's *direction−* output | → `/SIGN (37)` |
| board's signal ground | → `COM− (45)` |
| servo-on | `DI1 SON (9)` → `COM− (45)`, with `VDD (17)` → `COM+ (11)` |

`PULSE (43)` and `SIGN (36)` stay **unconnected** in this option. Screened cable, screen landed
at the drive. `P1-00` defaults to `0x0002` = pulse + symbol, which is what the board emits.

⚠ Open-collector caps the rate at **200 kpps** (MANUAL p. 11-1); line driver gives 500 kpps but
needs a differential source the gantry board does not have.

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person** — nothing
stops this machine automatically except software that may itself have failed. Racking is
undetected on every topology described above.


## ✓✓ 10. The Delta catalogue, read — `CN1` complete, and a `CN2` correction — 2026-09-26

Source: `DELTA_IA-ASDA_ASDA-A2_C_EN_20230214.pdf`, Delta's own ASDA-A2 catalogue, 72 pp.,
dated 2023-02-14, supplied by the owner. Page numbers below are the **printed** page numbers.

This closes §9.5's "not held" list. Every pin here is read off Delta's wiring diagrams, not
recalled: the `CN1` block is rendered four times — **p. 31 Position (PT) Control Mode**,
p. 32 (PR), p. 34 (S) and p. 35 (T) — identically each time.

⚠ **p. 31 is the page that matters for this machine**: PT is pulse-command input, which is
what the vendor gantry board emits.

### 10.1 `CN1` — the complete block (catalogue pp. 31–35)

**Pulse command input**

| pin | signal | | pin | signal |
|---|---|---|---|---|
| 43 | `PULSE` | | 41 | `/PULSE` |
| 36 | `SIGN` | | 37 | `/SIGN` |
| 38 | `HPULSE` | | 29 | `/HPULSE` |
| 46 | `HSIGN` | | 40 | `/HSIGN` |
| 35 | **`PULL HI_S`** | | | |

✓ The open-collector NPN option box on p. 31 shows exactly the recipe §3 already carried:
`VDD 17` → `Pull-hi_S 35`, controller into `/PULSE 41` and `/SIGN 37`, ground to `COM− 45`,
**"Max. input pulse frequency is 200 kpps"** printed on the diagram itself.

⚠ The two **line-driver** option boxes on the same page carry Delta's own warning:
*"It requires 5V power supply only. Never apply a 24V power supply."* That is the line-driver
path, not the open-collector one this machine uses — but it is the sentence to remember if
anyone proposes switching to line driver later.

**Supply and common**

| pin | signal |
|---|---|
| 17 | `VDD` (drive's internal 24 V) |
| 11 | `COM+` |
| 45, 47, 49 | `COM−` |
| 12, 13, 19 | `GND` |

**Digital inputs — ⚠ the defaults differ between control modes**

| pin | PT mode (p. 31) | PR mode (p. 32) |
|---|---|---|
| 9 | `DI1` = **`SON`** | `DI1` = `SON` |
| 10 | `DI2` = `CCLR` | `DI2` = `CTRG` |
| 34 | `DI3` = `TCM0` | `DI3` = `POS0` |
| 8 | `DI4` = `TCM1` | `DI4` = `POS1` |
| 33 | `DI5` = `ARST` | `DI5` = `ARST` |
| 32 | `DI6` = **`NL`** | `DI6` = `NL` |
| 31 | `DI7` = **`PL`** | `DI7` = `PL` |
| 30 | `DI8` = **`EMGS`** | `DI8` = `EMGS` |

⚠⚠ `DI6` / `DI7` / `DI8` are contact-B — an **open** input is an alarm (§3, MANUAL p. 3-39,
p. 5-2). This machine's limit switches are read by the gantry board, so all three float and the
drive alarms at power-up. Tie them to `COM− (45)` or set `P2-15 = P2-16 = P2-17 = 0`.
⚠ Zeroing `P2-17` disables the drive's own `EMGS` input — a **recorded decision**, not a
commissioning shortcut. See `SAFETY-RESIDUALS.md` 2026-09-26.

**Digital outputs**

| function | `+` pin | `−` pin |
|---|---|---|
| `DO1` `SRDY` | 7 | 6 |
| `DO2` `ZSPD` | 5 | 4 |
| `DO3` `HOME` | 3 | 2 |
| `DO4` `TPOS` | 1 | 26 |
| `DO5` `ALRM` | 28 | 27 |

Max output current 3 A, voltage 50 V (printed on the diagram).

**✓✓ Encoder pulse output — the pins §7 and §9.5 could not cite**

| signal | pin | | signal | pin |
|---|---|---|---|---|
| `OA` (A phase) | **21** | | `/OA` | **22** |
| `OB` (B phase) | **25** | | `/OB` | **23** |
| `OZ` (Z phase) | **50** | | `/OZ` | **24** |
| `OCZ` (Z open collector) | **48** | | `GND` | **13** |

⚠⚠ **This closes the citation, not the residual.** §9.1 records why: the mechanism §7 proposed
routes these into the **`ZMC`'s** `EA±`/`EB±`/`EZ±` inputs, and the `ZMC` was removed from this
machine on 2026-09-26. The vendor gantry board has **no encoder inputs**. **Racking remains
undetected.**

**Analogue**

`V-REF` 42, `T-REF` 18, `GND` 13 / 44, `MON1` 16, `MON2` 15.

### ⚠⚠ 10.2 `CN2` — correcting this repo's own table

§3 has carried a `CN2` encoder pin table since 2026-09-18, cited to "MANUAL p. 3-10". The
catalogue contradicts it on **three of five pins**, in four independent diagrams.

| signal | ✗ this repo, 2026-09-18 | ✓ Delta catalogue pp. 31–35 | wire colour |
|---|---|---|---|
| `T+` | pin 1 | **pin 5** | Blue |
| `T−` | pin 4 | pin 4 ✓ | Blue/Black |
| `+5V` | pin 7 | **pins 14, 16** | Red / Red & White |
| `GND` | pin 8 | **pins 13, 15** | Black / Black & White |
| — | shield at 9 | pins 7 and 9 shown **unused** | — |

**The catalogue's table is taken as correct** and supersedes the earlier one: it is Delta's own
published document, carries wire colours, and is rendered four times identically, against a
single reading of a manual page that is **no longer available on this session's container**.

⚠ Both readings are kept above rather than one silently replaced. A pin table that changed
without explanation is precisely what this project's standing rule about `⚠` notes exists to
prevent — and the earlier entry was not wrong about the thing that matters most, which is that
the link is **two-wire serial, not `A`/`B`/`Z` quadrature**, so *"the old encoder cable cannot
be reused even conductor by conductor"* still holds.

⚠⚠ **Nothing on this machine is to hand-solder a `CN2`.** `+5V` landing on the wrong pin
destroys the motor's encoder, which costs more than the drive. §10.4 has the part number for
the ready-made cable.

### ✓ 10.3 The motor decoded — `ECMA-C20604RS`

The catalogue's naming note (repeated on pp. 20–29, item 4) reads: *"The boxes in the model
names are for encoder resolution types (`1`: Incremental encoder, 20-bit; `2`: Incremental
encoder, 17-bit; `A`: Absolute type)."*

`ECMA-C` **`2`** `0604` **`R`** `S` therefore decodes as:

| field | value | meaning |
|---|---|---|
| encoder | `2` | **incremental, 17-bit** — 131 072 counts/rev |
| brake | `R` | no brake, with oil seal (already recorded, §6) |

✓ **Incremental confirms no battery box is needed**, which §3 already stated, and it selects
the *incremental* encoder cable in §10.4 rather than the absolute one.

⚠ It also sharpens §3c rather than changing it. §3c's argument was that the old motor's
2500 ppr encoder already resolved ~1 µm at the screw, ten times finer than the host's 10 µm
command step, so the servos were not the source of the imprecision. A 17-bit encoder on a
10 mm lead resolves **~0.08 µm**. The new motor is ~13× finer again, against the same 10 µm
command step. **That strengthens §3c's conclusion: the bottleneck is upstream of the servo.**

### ✓ 10.4 Parts for `ASD-A2-0421-L` + `ECMA-C20604RS` (catalogue p. 61)

The catalogue's combination table lists, under *400 W Servo Drive and 400 W Low Inertia Servo
Motor* (`ASD-A2-0421-` with `ECMA-C□0604□S`):

| item | part number |
|---|---|
| Power cable, **without** brake | `ASD-ABPW0003` (3 m) / `ASD-ABPW0005` (5 m) |
| Power connector, without brake | `ASDBCAPW0000` |
| **Incremental encoder cable** | **`ASD-ABEN0003`** (3 m) / `ASD-ABEN0005` (5 m) |
| Encoder connector | `ASD-ABEN0000` |
| Absolute encoder cable (not ours) | `ASD-A2EB000X` |

✓ `R` = no brake, so the **without-brake** power cable is the right one.

**`CN1` accessories** (catalogue pp. 42 and 59):

| item | part number | note |
|---|---|---|
| I/O signal connector, `CN1` | `ASD-CNSC0050` | the bare 50-pin connector kit — still hand-wiring |
| **`CN1` I/O connector unit** | **`ASD-IF-SC5020`** | ✓ breakout to a **screw terminal block**, 0.5 m cable included |

✓✓ **`ASD-IF-SC5020` is the answer to "should the technician hand-solder `CN1`?"** — it brings
the pins out to screw terminals, so the seven wires this machine needs are screwed down instead
of soldered onto a 50-pin high-density connector. ⚠ Its own terminals are numbered
independently of `CN1` (its drawing on p. 60 shows `PIN1:VDD`, `PIN11:PULL_HI_PS`,
`PIN12:/PULSE`, `PIN14:/SIGN`, `PIN3:COM−`, `PIN4:DI1−` …), so **the two numbering schemes must
not be mixed**. If this unit is bought, wire to *its* numbers, not to `CN1`'s.

### 10.5 ⚠ What is still not settled by this document

- **The 5 V / 24 V question at the vendor board.** §9.3 — still the blocking measurement, and
  the catalogue cannot answer it because it is a fact about the other end of the wire.
- **`P1-44` / `P1-45`**, the electronic gear ratio. The catalogue is a selection guide; the
  parameter chapter is in the user manual, which is not on this container.
- **The rated-speed / lead arithmetic.** Unchanged and still needs a ruler (§8.3, `CLAUDE.md`).

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person** — nothing
stops this machine automatically except software that may itself have failed. Racking is
undetected on every topology currently described here, and `Y1`/`Y2` must carry identical gear
ratios.


## ⚠⚠ 11. Motion moves to the `ZMC` — and §9.6's wiring recipe is now the wrong one — 2026-09-26

Owner: *"برد کارخونه رو دیگه مهم نیست چون می‌خوایم فرمان رو به `ZMC` بسپریم."* Logged in
`SAFETY-RESIDUALS.md` (2026-09-26, fourth entry) ahead of this section.

⚠ **Stated direction, not fitted hardware.** The `ZMC304X-1` was removed from this machine
earlier the same day (§8.1) and has not been refitted. §9.2's topology table gains its third
column back.

### ⚠⚠ 11.1 Stop: the open-collector recipe in §9.6 no longer applies

§9.6 gave MANUAL option `C3-1` — open-collector NPN off the drive's own 24 V — because the
**vendor gantry board** was the pulse source and §3 establishes its outputs as common-positive
with the controller sinking. That premise is gone.

The `ZMC304X-1` emits **5 V differential line driver**, on two independent sources:

- the `ZMC` manual §2.2.8.2: *"脉冲输出有四个端子：`PUL+`、`PUL−`、`DIR+`、`DIR−`"* and
  *"控制器 5V 脉冲轴和编码器接口采用内部电源"* (`MOTION-CONTROLLER-SELECTION.md` §7)
- the seller, asked directly whether the output was 5 V differential or 24 V open collector:
  **`5V的`** (§8)

And Delta's catalogue p. 31 prints, on both line-driver option boxes:
***"It requires 5V power supply only. Never apply a 24V power supply."***

✓✓ **These match exactly.** A `ZMC` 5 V line driver into Delta's line-driver input is the
pairing both documents describe, and it is strictly better than the recipe it replaces:

| | §9.6 open-collector (vendor board) | §11.2 line driver (`ZMC`) |
|---|---|---|
| max pulse rate | **200 kpps** (catalogue p. 31) | **500 kpps** (MANUAL p. 11-1) |
| `PULL HI_S 35` jumper | required | **not used** |
| level converter | ⚠ needed if the board is 5 V | **not needed** |
| pins used | `/PULSE 41`, `/SIGN 37` only | all four |

⚠ **The open-collector instructions handed to the technician on 2026-09-26 are superseded by
§11.2 and must not be wired.** They are kept in §9.6 as the recipe for the vendor-board
topology, which is still the topology the machine is in today.

### ✓ 11.2 `ZMC304X-1` DB26 → Delta `ASD-A2-0421-L` `CN1`, line driver

`ZMC` pins from `MOTION-CONTROLLER-SELECTION.md` §11 (DB26 table); Delta pins from §10.1
(catalogue p. 31).

| `ZMC` DB26 | signal | → | Delta `CN1` | signal |
|---|---|---|---|---|
| **23** | `PUL+` | → | **43** | `PULSE` |
| **11** | `PUL−` | → | **41** | `/PULSE` |
| **9** | `DIR+` | → | **36** | `SIGN` |
| **22** | `DIR−` | → | **37** | `/SIGN` |
| 10 / 20 / 24 | `GND` | → | `COM− 45` | signal ground |

⚠ The `ZMC` manual's red note, printed twice: *"如果接了高速差分脉冲口或者编码器必须把控制器
24 脚 `GND` 和 …"* — when the high-speed differential port **or the encoder** is used, the
controller's pin-24 `GND` must be tied to the drive side. Both are used here.

⚠ §2.2.8.2 also advises *"速度满足要求时优先使用低速差分脉冲口"* — prefer the **low-speed**
differential port where the speed allows. At the migrated 100 pulses/mm it does.

⚠ `ZMC` DB26 pin 7 (`+5V`) and pin 14 (`0VCC`, a +24 V **output**) are supplies, not signals.
**Neither is used in this wiring**, and pin 14 in particular must not reach a 5 V input.

**Servo enable:** `ZMC` DB26 pin 3 is `OUT12-17 / ENABLE`, which the manual recommends for
drive enable, into Delta `DI1 SON (9)` with `VDD 17` → `COM+ 11`. ⚠ `DI6 (32)` / `DI7 (31)` /
`DI8 (30)` remain contact-B and still float — §9.4 and §10.1 unchanged.

**Encoder feedback — the reason this topology matters:**

| Delta `CN1` | signal | → | `ZMC` DB26 |
|---|---|---|---|
| 21 / 22 | `OA` / `/OA` | → | 17 / 4 (`EA+` / `EA−`) |
| 25 / 23 | `OB` / `/OB` | → | 18 / 5 (`EB+` / `EB−`) |
| 50 / 24 | `OZ` / `/OZ` | → | 19 / 6 (`EZ+` / `EZ−`) |

✓✓ This is what makes **racking detectable** — see `SAFETY-RESIDUALS.md` 2026-09-26 (fourth).
⚠ It is a plan, not a protection: nothing is wired and no comparison threshold is chosen.

### ⚠ 11.3 The measurement that survives the change

§9.3 made the pulse-header voltage blocking. The *question* changes — the source is now the
`ZMC`, not the vendor board — but it does not disappear:

**Meter on DC, `ZMC` DB26 pin 23 (`PUL+`) to pin 24 (`GND`).** Under 5 V → wire as §11.2.
Near 24 V → stop; the documents are wrong and a level converter is needed.
(`MOTION-CONTROLLER-SELECTION.md` §14 already carries this step.)

✓ It is now a *confirmation* rather than an unknown: two independent sources say 5 V, where the
vendor board had none.

### ⚠⚠ 11.4 Four jobs the vendor board is still doing

`CLAUDE.md`'s controller table gives `192.168.1.116:1000` five jobs — **X, Y, the feeders, the
conveyor and its clamp, and the vacuum pump.** This decision moves one of the five.

| load | count | source |
|---|---|---|
| feeder positions | **80** | `smt-contract/src/migration.rs`, `fdsj.txt` |
| conveyor rails | 3 | `conveyor.rs` (前段进板 / 贴片段传板 / 后段送板) |
| clamp cylinder | 1 | `udp-protocol.md` §10.21 (`10182k` / `10182q`) |
| vacuum pump | 1 | `10188q` / `10188k` |
| rail-width motor | 1 | `10<±mm×400>B` |

Against the `ZMC304X-1`: **4 pulse axes, `IN0`–`IN23` (24 inputs), `OUT0`–`OUT11` (12
outputs)**, with per-axis outputs the manual restricts to enable (*"轴内输出只能做使能"*).

**80 feeders do not fit in 12 outputs**, and the conveyor, clamp and pump come after them.

⚠ Raised as an open question, not as an objection. For **motion** this decision is
well-supported and unlocks two residuals. But *"the vendor board no longer matters"* cannot
hold for the whole machine unless something else drives the feeders, and nothing in this repo
identifies what. **Until answered, the gantry board stays in the architecture** — with its
standing note that a stop over one link does not reach the other board.

### ⚠ 11.5 What becomes this project's problem

If the `ZMC` commands X/Y, three things the vendor firmware did silently become ours:

- **Homing.** Including the **initial stop position** and the homing speeds, which
  `udp-protocol.md` §10.37 identified in the vendor's ok-handshake parameter push — the leading
  explanation for the owner's original *"the gantry used to stop at the beginning and now does
  not."* ⚠ That explanation becomes **moot for motion**: the push targeted the vendor board.
  The behaviour it produced is now ours to implement.
- **Travel limits.** The switches must reach the `ZMC`'s inputs, and something must act on
  them. See `SAFETY-RESIDUALS.md` — the inputs exist; nothing reads them yet.
- **`Y1`/`Y2` coordination.** §12 records `Y` as two independent axes on a `-1` that cannot
  interpolate, with a 1:1 electronic cam as the fallback. ⚠⚠ Identical gear ratios remain
  mandatory regardless — `P1-44`/`P1-45` byte-identical on both Delta drives.

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person** — nothing
stops this machine automatically except software that may itself have failed. Racking is
undetected today and travel limits are unenforced at both ends of the chain.


## ✓ 12. The split, settled — three controllers, by design — 2026-09-26 (owner)

Owner: *"فیدرها و مکش‌ها قرار شد روی برد کارخونه بمونه، فقط گانتری و محورها بیاد روی `MC`."*
Logged in `SAFETY-RESIDUALS.md` (2026-09-26, fifth entry) ahead of this section.

✓✓ **§11.4's open question is closed, and closed favourably.** The 80-feeder / 12-output
arithmetic never arises, because the feeders were never going to the `ZMC`. Each controller
keeps what it is actually suited to:

| controller | link | owns | why it fits |
|---|---|---|---|
| `ZMC304X-1` | its own | **X, Y1, Y2** | 4 pulse axes, encoder inputs, 24 DI |
| vendor gantry | `192.168.1.116:1000` | feeders (80), conveyor + clamp, vacuum pump, rail width | already has the output count and the tuned firmware |
| vendor head | `192.168.2.116:2000` | 12 Z lifts, 12 rotations, 24 valves, purge | unchanged |

⚠ **Stated direction, not fitted.** The `ZMC` is out of the machine as of §8.1 and has not been
refitted; the drives are `PS100` on the vendor board today.

### ⚠⚠ 12.1 The rewiring hazard, because this is the week it can happen

On 2026-09-26 the drives were wired **back to the vendor gantry board**. That board's X / Y1 /
Y2 pulse headers remain, its firmware still believes it owns three axes, and `udp-protocol.md`
records live datagrams that command them.

**Remove the vendor board's pulse wiring before connecting the `ZMC`, not after.**

- Electrically: `MOTION-CONTROLLER-SELECTION.md` §10 — *two line drivers on one differential
  pair is an electrical fault.*
- Logically: a stale code path, the vendor Windows app, or a hand-typed datagram to `:1000`
  would command an axis the `ZMC` is also commanding.
- ⚠ §3d records that the control cables were **cut** and that unlabelled bundles make X / Y1 /
  Y2 indistinguishable. **Label both the old and the new bundles with their axis.**

**Disconnect, label, then wire.**

### ✓ 12.2 Consequences that resolve

- **The `ZMC`'s fourth axis is genuinely spare.** §5 earmarked it for the rail-width motor;
  the rail width stays on the gantry board (`10<±mm×400>B` to `:1000`, §10.29), so the axis is
  free. ⚠ Don't spend it without a reason — it is also the only headroom this controller has.
- **§10.37's ok-handshake parameter push splits in two.** Its *motion* half — the initial stop
  position `51…S` / `52…S` and the homing speeds — becomes **moot**, because that board no
  longer moves the gantry. Its *link-up* half does not: `ok` is still how `:1000` announces
  itself (§10.38), and the feeders, conveyor and pump are still reached over that link.
  ⚠ Whether the board needs the push at all when only its non-motion functions are used is
  **untested** and should not be assumed either way.
- **Homing and the initial stop position are now unambiguously this project's problem**, on the
  `ZMC`. §11.5 stated this conditionally; it is now unconditional. ⚠ The owner's original
  report — *"the gantry used to stop at the beginning and now does not"* — stops being a
  question about a missing datagram and becomes a feature to implement.

### ⚠ 12.3 What still has to be answered

1. ⚠⚠ **Meter `ZMC` DB26 pin 23 (`PUL+`) to pin 24 (`GND`).** Under 5 V → wire per §11.2.
   Near 24 V → stop. Two documents say 5 V; neither is this unit.
2. ⚠⚠ **`P1-44` / `P1-45` against a ruler**, per axis, and **byte-identical on `Y1` and `Y2`**.
   Nothing detects racking today.
3. **Where do the X / Y limit and home switches terminate?** They currently reach the vendor
   gantry board. With motion on the `ZMC`, they have to reach the `ZMC`'s `IN0`–`IN23` instead —
   a rewire nobody has scoped, and the precondition for closing
   `NoControllerSideTravelLimit`.
4. **How does a stop reach three controllers?** See `SAFETY-RESIDUALS.md` — `smt-contract`'s
   arm gate is per-command, not per-link, and nothing models "two of three accepted the stop".

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person** — now the
only thing that reaches all three controllers. Racking is undetected and travel limits are
unenforced at both ends of the chain.


## ✓ 12.4 The cables are bought pre-terminated — the build sheet — 2026-09-26 (owner)

The owner bought two ready-made assemblies rather than hand-soldering, which retires §10.4's
concern entirely:

| assembly | code | goes to |
|---|---|---|
| 伺服 I/O 控制线, **50 芯满焊点**, SCSI 50-pin | `SCSI50-I/O-*-L` | Delta `CN1` |
| 伺服 I/O 控制线, **20 芯满焊点**, SCSI 20-pin 公头 | `SCSI20-I/O-*-L` | Delta `CN2` |

Both are double-shielded, 0.5–5 m, connector on one end and **numbered ferrules (号码管) on the
flying-lead end**, one per pin. The product note on both: 《按照图纸接对应的号码管，需短接的脚位
直接连在一起》 — *wire the numbered sleeve to what the drawing says, and join pins that need
shorting directly.* So every wire carries its own `CN1`/`CN2` pin number and no pin has to be
identified by position.

✓✓ **The 20-pin `CN2` cable independently corroborates §10.2's correction.** The table this repo
carried until today put `CN2` on five conductors at pins 1/4/7/8/9 — a **9-pin** connector.
Delta's catalogue puts `+5V` at 14/16 and `GND` at 13/15, which requires at least sixteen. The
part the owner was sold for a Delta `CN2` is a **20-pin SCSI**. The catalogue's reading is the
one the physical connector agrees with.

### The wire list — Delta `ASD-A2-0421-L` on the `ZMC`, line driver (§11.2)

⚠ This is the **`ZMC` topology** (§11/§12), not the vendor-board topology of §9.6. Only the
wires below are used; **every other ferrule is cut back and insulated individually** — fifty
loose conductors behind a drive is its own hazard.

**`CN1` — motion**

| `CN1` ferrule | signal | to |
|---|---|---|
| **43** | `PULSE` | `ZMC` DB26 **23** `PUL+` |
| **41** | `/PULSE` | `ZMC` DB26 **11** `PUL−` |
| **36** | `SIGN` | `ZMC` DB26 **9** `DIR+` |
| **37** | `/SIGN` | `ZMC` DB26 **22** `DIR−` |
| **45** | `COM−` | `ZMC` DB26 **24** `GND` |

⚠ The `ZMC` manual's twice-printed red note: when the differential pulse port **or the encoder**
is used, controller pin-24 `GND` must be tied to the drive side. Both are used here, so the
`45`↔`24` tie is mandatory, not optional.

**`CN1` — encoder feedback (this is what makes racking detectable)**

| `CN1` ferrule | signal | to |
|---|---|---|
| **21** / **22** | `OA` / `/OA` | `ZMC` DB26 **17** / **4** |
| **25** / **23** | `OB` / `/OB` | `ZMC` DB26 **18** / **5** |
| **50** / **24** | `OZ` / `/OZ` | `ZMC` DB26 **19** / **6** |

**`CN1` — enable and the contact-B inputs**

| `CN1` ferrule | signal | to |
|---|---|---|
| **17** | `VDD` (internal 24 V) | joined to **11** |
| **11** | `COM+` | joined to **17** |
| **9** | `DI1` `SON` | ⚠ see below |
| **32** / **31** / **30** | `DI6 NL` / `DI7 PL` / `DI8 EMGS` | joined to **45** `COM−`, **or** `P2-15 = P2-16 = P2-17 = 0` |

⚠⚠ **`DI1 SON` is the one line this repo cannot specify yet.** Enabling it means pulling pin 9
to `COM− 45`, so it needs a **sinking (NPN) output** from the `ZMC` (DB26 pin 3,
`OUT12-17 / ENABLE`). **Whether the `ZMC`'s outputs are NPN or PNP is not recorded anywhere in
this repo** — §7's DB26 table names the pin's function, not its type. Meter it, or read it out
of the `ZMC` manual, before wiring.

⚠⚠ **Do not hardwire `9` to `45` "just to get it running."** That permanently energises a
gantry servo with no controller in the path — the same hazard as `PA53 = 1` on a `PS100`, and
on a machine with **no controller-side travel limits, no guard interlock, and an E-stop that
needs a person** (`SAFETY-RESIDUALS.md`). Enable belongs to the controller.

### ⚠ `CN2` covers the drive end only

The `SCSI20` assembly terminates `CN2` at the **drive**. The **motor** end is the `ECMA`
encoder connector, which this cable does not carry.

| `CN2` ferrule | signal | colour (catalogue) |
|---|---|---|
| **5** | `T+` | Blue |
| **4** | `T−` | Blue/Black |
| **14**, **16** | `+5V` | Red / Red & White |
| **13**, **15** | `GND` | Black / Black & White |

Pins 7 and 9 are shown unused; the rest are unused.

⚠ Either buy `ASD-ABEN0003` complete (§10.4) and skip this cable for `CN2`, or join this cable
to the motor's own encoder lead **colour to colour** using the catalogue's colours above. ⚠⚠
`+5V` onto a data pin destroys the encoder, which costs more than the drive — so whichever
route is taken, **ring the joins out with a meter before the drive is powered.**

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person** — the only
thing that reaches all three controllers. Racking is undetected and travel limits are
unenforced at both ends of the chain.


## ✓✓ 13. Is `-M` equivalent to `-L`? — the model-type table, read column by column — 2026-09-26

Owner: *"`ASD-A2-0421-M` این با `L` برابره؟"* Asked before a third drive purchase, so it is
answered from the table rather than from recollection — the `-F` episode (§6.2) is what that
caution is for.

Source: Delta's ASDA-A2 catalogue **p. 13, *Model Explanation*** — the same table the owner's
manual carries at p. 1-6, and which §6.2 already quoted for the `F` row.

| Type | RS-485 (CN3) | Full-closed (CN5) | Ext. DI (CN7) | EtherCAT | CANopen | DMCNET | Analog | **Pulse input port** | PR params | E-CAM |
|---|---|---|---|---|---|---|---|---|---|---|
| **L** | ○ | ○ | X | X | X | X | ○ | **○** | ○ | X |
| U | ○ | ○ | ○ | X | X | X | ○ | ○ | ○ | ○ |
| E | X | X | ○ | ○ | X | X | X | **X** | ○ | X |
| F | ○ | ○ | X | X | X | ○ | X | **X** | ○ *2 | X |
| **M** | ○ | ○ | X | X | **○** | X | ○ | **○** | ○ | **○** |

### ✓✓ `-M` is a strict superset of `-L`

Compared column by column, `M` matches `L` on **every** column this project uses and adds two:

| column | `L` | `M` | matters here? |
|---|---|---|---|
| **Pulse input port** | ○ | **○** | ✓✓ **the decisive one** — this is the column that reads `X` on `-F` and killed it |
| RS-485 (CN3) | ○ | ○ | ✓ the diagnostic channel; **`L` already has it**, so `M` adds nothing here |
| Full-closed (CN5) | ○ | ○ | linear-scale option, same on both |
| Analog voltage | ○ | ○ | unused |
| PR parameters | ○ | ○ | unused — this machine runs PT |
| Ext. DI (CN7) | X | X | same |
| EtherCAT / DMCNET | X | X | same |
| **CANopen** | X | **○** | ⚠ a genuine addition, and **not needed** — the `ZMC` commands by pulse |
| **E-CAM** | X | **○** | ⚠ *"E-CAM can only be used in PR mode"* (note 3). This machine runs **PT**, so it is **unusable here** |

**So: yes. `-M` has every capability this project needs, and nothing `-L` has is missing from
it.** Both additions are real but neither is reachable from the topology this project has
chosen — a fair summary is *"`-M` costs nothing in capability and buys nothing we can use."*

✓ This agrees with what §6.2 already recorded from the owner's manual p. 1-6 while examining
the `F` row: *"Pulse Input = `X` … `○` for `L`, `U` and `M`."* **Two independent documents, the
manual and the catalogue, both put `M` in the pulse-capable group.**

### ⚠ The one real caveat: `-M` may ship in CANopen mode

`-M` sits in the catalogue's **Network Model** block alongside `-E` and `-F`, and §6.2 recorded
from the manual p. 8-40 that `P1-01` (*Mode and Control Command*) has *"Default: `0x000C` (for
EtherCAT models), `0x000B` (for DMCNET models), `0x0000` (for other models)"*, with `0x000B`
being the DMCNET/CANopen row and `0x0000` being `PT`.

⚠ **So an `-M` may arrive set to CANopen and refuse pulses until `P1-01` is set to `0x0000`
and the drive is power-cycled** (`P1-01` is marked `●`, not effective until re-power).

⚠⚠ **This is a parameter, not a hardware limit — which is exactly what makes it different from
`-F`.** On an `-F` the pins do not exist: §6.2 found no `PULSE`, `SIGN`, `HPULSE`, `HSIGN` or
`PULL HI` anywhere on its Communication Mode `CN1` block, with `DI1`–`DI4` reading *"Reserved"*.
On an `-M` the table says the port is fitted; only the mode has to be selected.

⚠ Note 2 (*"when applying communication mode (A2-E, -F, -M models), PR parameters can be read
and written through DMCNET only"*) is about **PR** mode over the fieldbus. This machine runs
**PT**, so it does not bite.

### ✓ Prove it on the bench before trusting the table — the test already exists

§6.2 designed a free test for the `-F` dispute. It applies unchanged, and this time a **pass**
is the expected result:

1. **Control power only** — 220 V on `L1C` / `L2C`. No motor, no main power, no `CN1` wiring.
   ⚠ Still 220 V; treat it as live.
2. Read **`P1-01`**. If it reads `0x000B`, set it to **`0x0000`** (`PT`), power-cycle, read
   back. It should hold.
3. Set **`P0-02 = 4`** — *input pulse number of pulse command* (manual p. 4-6).
4. Jumper **`VDD (17)` → `PULL HI_S (35)`** and tap a wire between **`/PULSE (41)`** and
   **`COM− (45)`**.
5. **Watch the counter.** It moves ⇒ the drive takes pulses, and `-M` is settled for this
   machine.

⚠ This is the third drive purchase for this gantry. The table is good evidence and the test
costs an afternoon; **do the test before the drives are mounted**, not after.

⚠ **Standing residuals, because this is a safety-relevant path:** single-channel safety wiring,
no external device monitoring, no guard interlock, and **the E-stop needs a person**. ⚠ Neither
`-L` nor `-M` adds a safety function — `STO` is on `-E` and `-LN` only (§6.2's model matrix),
and `-E` has no pulse input. **No drive this machine can use adds a safety function**, which
has now been true of three separate drive families.

---

## ✓✓ 14. Single pulse or double pulse from the `ZMC`? — 2026-09-27 (owner)

Owner, asked plainly: *"از طریق کنترلر `ZMC` تو درخواست تک پالس میفرستی یا دو پالس؟"* — does the
command go out as **single pulse** (pulse + direction, 脉冲+方向) or **double pulse**
(`CW`+`CCW`, 双脉冲)?

**Answer: single pulse.** Checked from three independent places in this repo's own evidence, all
agreeing, and one of the three makes the other option physically impossible.

### 14.1 The `ZMC` hardware has no second pulse pair

`ZMC304X/306X` hardware manual §2.2.8, the `DB26` axis-port pin table (transcribed in
`MOTION-CONTROLLER-SELECTION.md` under *"The `DB26` axis pinout, from the factory manual"*, and
quoted in §11.2 above) gives **exactly two signal pairs per axis**:

| pin | signal | manual's own wording |
|---|---|---|
| **23** | `PUL+` | 伺服或步进**脉冲**输出 |
| **11** | `PUL−` | 伺服或步进**脉冲**输出 |
| **9** | `DIR+` | 伺服或步进**方向**输出 |
| **22** | `DIR−` | 伺服或步进**方向**输出 |

One pulse pair, one direction pair. **There is no second pulse output**, and a double-pulse
scheme requires one — `CW`+`CCW` means two pulse trains, not a pulse train plus a level. The
manual names these 脉冲输出 and 方向输出, not `CW`/`CCW`. So on this controller the question is
settled by the connector, not by a setting.

✓ This also confirms §11.2's wire map was already drawn for single pulse: `PUL+ → PULSE 43`,
`DIR+ → SIGN 36` on a Delta `CN1`, and `PUL+ → PULS+ 5`, `DIR+ → SIGN+ 6` on a `PS100`.

⚠ **`DIR±` must actually be wired.** With only `PUL±` connected the axis runs in one direction
only — which presents as a fault and is not one. §12.4's build sheet carries both pairs; this is
the reason they are both there.

### 14.2 Both drive families already default to single pulse

Neither drive needs a parameter change for this, which is worth stating because so little else
on this machine has been free:

| drive | parameter | factory default | means |
|---|---|---|---|
| `PS100` (fitted, §8.3) | `PA14` `位置指令脉冲输入方式`, range 0–3 | **`0`** | **脉冲+方向** ✓ |
| Delta `-L` / `-M` (on exchange, §9) | `P1-00` (MANUAL p. 8-37) | **`0x0002`** | **pulse + direction** ✓ |

On a `PS100`, `PA14 = 1` would be `CCW/CW` (double pulse) and `2` would be `A/B` quadrature;
on a Delta, `P1-00 = 1` is `CW` + `CCW` and `0` is `AB` phase. **Neither is wanted, and neither
is the default.** The `ZMC`'s output format and both drives' input defaults coincide.

⚠ On the Delta this still depends on `P1-01` being the `PT` position mode — §13 records that an
`-M` may ship in CANopen mode at `0x000B`. `P1-00` is meaningless until `P1-01` is `0x0000`.

### ⚠⚠ 14.3 What is *not* confirmed: `ATYPE` on the `ZMC` side

The terminals force single pulse; the **firmware still selects the format**, and this project
has read `ATYPE = 7` off this unit without the table that decodes it.
`MOTION-CONTROLLER-SELECTION.md`'s *"The console exists, and the controller answered"*
(2026-09-21) already stands on this and is not softened here:

> ⚠ `ATYPE = 7` is reported here as read, **not as understood** … an `ATYPE` that selects the
> wrong pulse format (quadrature rather than pulse+direction, say) moves a motor in a way
> nobody predicted.

The `ATYPE` code table lives in the **ZBasic software manual**, which this repo does not hold.
⚠ **No value is guessed here.** The `-F` episode is what that caution is for: four documents
were needed to establish one letter's meaning, and inventing it would have cost three drives.

**Ask the seller for the `ATYPE` table** — or, more narrowly, what `7` selects. It is one line
of an answer and it gates the first commanded move.

### ⚠⚠ 14.4 The safety consequence, restated because this is a motion path

⚠⚠ **`ATYPE` must be identical on `Y1` and `Y2`.** Two sides of one gantry given two pulse
formats is the same failure as two different gear ratios: the sides disagree, the gantry racks,
and **nothing on this machine detects racking** (§3, and §9.1/§11 for why the encoder route is a
plan rather than a protection). This joins `PA11` / `P1-44`-`P1-45` on the list of values that
must be byte-identical across the two `Y` drives.

⚠ And unchanged before any first motion command: **both `Y` couplings stay open** until the
per-side direction check is done — `NoControllerSideTravelLimit` means nothing in software stops
a wrong-direction move, and `PA20`'s factory `1` disables the drive's own limits too — and **a
hand on the E-stop** for the first home with couplings closed. It is the only stopping mechanism
this machine has, it is single-channel, and **it needs a person**.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person. This section reads manuals;
it changes no hardware, so there is no `SAFETY-RESIDUALS.md` entry to precede it.

---

## ⚖ 15. The `NPN` and `ATYPE` answers, checked against the manuals — 2026-09-27

The owner relayed two answers to §12.4's and §14.3's open questions. Both are checked here
against the documents this repo holds rather than accepted. **One is confirmed, one is half
right in the dangerous half, and one debugging instruction is built on a symptom that does not
exist.**

### ✓ 15.1 CONFIRMED — the `ZMC`'s general outputs are `NPN` (sinking)

Claim: *the `ZMC304X`'s outputs are `NPN` (leakage type); when ON the pin is pulled to 0 V.*

**Confirmed**, from the `ZMC304X/306X` hardware manual §2.2.5, the **输出电路** diagram: a MOS
transistor whose source sits on **`EGND`** and whose drain is the `OUT` line, driven through an
opto-coupler, with a freewheel diode up to **`E24V`**. The output **sinks the pin to `EGND`**.
That is `NPN` / sinking / 漏型 — a low-side switch, load wired from +24 V down to the `OUT` pin.

✓ **This closes §12.4's open question** and the third item of §12.3.

⚠ One qualification on provenance: the word `NPN` **appears nowhere in the manual's text** — the
finding is read off the circuit diagram, not off a sentence. Cited that way deliberately.

⚠ The per-axis output (`DB26` pin 3, `OUT12-17/ENABLE`) carries the manual's own warning that it
is **不带电流放大** — no current amplification — so its drive current is lower than `OUT0-11`'s.
Check it against the `PS100` `DI` input current before relying on it for `SON`.

### ⚠⚠ 15.2 WRONG in the dangerous half — the **pulse** outputs are not `NPN`

The same claim extended `NPN` to *"the digital **and pulse** outputs"*. **The pulse outputs are
not in that domain at all.** Manual §2.2.1, red note:

> **`5V 轴和编码器接口采用内部电源，IO 采用外部电源`**

`PUL±`/`DIR±` are a **5 V differential line driver** on the controller's *internal* supply —
which is what the owner's meter read on 2026-09-26 — while `OUT0-11` sit in the *external* 24 V
`IO` domain whose circuit §15.1 describes. They are two separate electrical domains and only
one of them has a sink/source question.

⚠⚠ **Why this matters more than a terminology quibble.** Read as `NPN`, `PUL±` invites an
open-collector treatment with a pull-up to 24 V. A `PS100`'s `PULS±`/`SIGN±` inputs are
**destroyed above 5 V** (`MOTION-CONTROLLER-SELECTION.md` §4.4.3). The correction to pass on:
**脉冲口是 5V 差分，不是 NPN，绝对不能接 24V。**

### ⚠⚠ 15.3 The `COM`/`E0V` recipe — pin numbers right, and it walks into a damage warning

Claim: for an `NPN` controller, tie `COM` (pin 16) to +24 V and `E0V` (pin 43) to system 0 V.

✓ **The pin numbers are correct** (`PS100` manual p. 27): `COM` 16, `E0V` 43, `E24V` 44. ✓ And
so is the premise — p. 27 states `COM 端为共阳或共阴接口，输入电平为 12V-24V`, so the drive
genuinely accepts either polarity.

⚠⚠ **But p. 36 carries an explicit damage warning the recipe omits:**

> **`切勿将上位装置的 GND 端子与伺服驱动器 E0V 端子相连接，否则将损坏机器。`**
> *Never connect the host device's `GND` terminal to the servo drive's `E0V` terminal, or the
> machine will be damaged.*

p. 42 shows what that `COM`/`E0V` pairing is actually for: an **external** 24 V supply —
external `+24V` → pin 16, external `0V` → pin 43. `E0V` is that supply's return, not a signal
ground to be bonded to the controller. Read "system 0 V" as the `ZMC`'s `EGND` and the
instruction lands on the warning.

✓ **The route that avoids it:** take 24 V from the `ZMC`'s own **`DB26` pin 14 `OVCC`**, which
the manual labels `+24V 输出（建议仅供伺服 IO）` — recommended for exactly this. Isolation is
kept and no grounds are bonded. The drive's own isolated `E24V 44` / `E0V 43` pair (20–28 V,
**100 mA max**) is the alternative.

⚠ **Pin correction to §12.4, which was written for the Delta.** On a `PS100`, `DI1 SON` is
**pin 20** with `COM` **pin 16** (p. 27, `DI1 20 伺服使能`). Pin 9 is the **Delta** `CN1`'s `DI1`.
With `PS100` fitted, §12.4's wire list is the wrong list — it is the Delta's.

⚠ The parameters are `PA14` and `PA80`, not `FA-14`/`FA-80`. Trivial in itself; it indicates the
source was not reading this manual.

### ⚠⚠ 15.4 A debugging instruction aimed at a symptom nobody reported

The relayed answer ends *"look elsewhere for the one-directional-rotation problem"*. **No such
symptom exists on the `ZMC`.**

That sentence originates in **§14.1 of this document, as a warning**: *"with only `PUL±`
connected the axis runs one direction only — which presents as a fault and is not one."* It is
advice about what to avoid when wiring, and it has come back as an observed fault.

The real historical symptom — §3f, 2026-09-19, *one runs, one does not move, one turns the wrong
way* — was on the **old servos through the vendor board**, and it was **closed on 2026-09-20**:
one `PS100` was dead, with `Er-4` persisting while `CN1` was physically disconnected. Different
drives, different controller, already answered.

⚠ Recorded because a fabricated premise costs bench time and, on a machine with no
controller-side travel limits, aims that time at the wrong subsystem.

### ✓ 15.5 Answered from the manual: `DIR` is per-axis, not shared

The relayed answer suggests asking the seller whether `DIR` is independent per axis. No need —
each axis has its **own `DB26` connector** carrying its own `PUL±`/`DIR±` (§2.2.8), and §2.2.4 /
§2.2.5 both note `每轴信号里面另有 1 个通用输入口 / 输出口`. Nothing is shared between axes.

### ⚖ 15.6 `ATYPE = 7` — not verifiable here, but corroborated by two independent facts

Claim: `7` = `脉冲方向方式步进或伺服+EZ信号输入` — pulse+direction, with `EZ` (Z-phase) input.

⚠ **This is not confirmed.** The `ATYPE` code table is in the **ZBasic software manual**, which
this repo still does not hold, and no value is asserted here on recollection — §14.3's caution
stands unchanged.

⚖ But the claimed meaning is **consistent with two things this repo does hold**, which is worth
recording as corroboration rather than proof:

| the claim says | this repo independently has |
|---|---|
| 脉冲方向方式 (pulse + direction) | the axis connector carries **only** `PUL±`/`DIR±` (§14.1) |
| `+EZ` 信号输入 | the same connector carries `EZ+ 19` / `EZ− 6` (§2.2.8 pin table) |

**One photograph of that row settles it.**

### ✓✓ 15.7 If `7` is right, there is a real gain in it: an index pulse for homing

A `PS100` has the matching signal — `OZ+ 30` / `OZ− 15`, Z-phase differential output, 3.5–4 V
(p. 27) — which lands in the `ZMC`'s `EZ+ 19` / `EZ− 6`. That gives an **index pulse for precise
homing**, and homing is one of the three jobs §11.5 records as having become this project's
problem when motion left the vendor board.

⚠ This does **not** revive racking detection. §9.1 and the 2026-09-20 finding stand: one pulse
per revolution is ≈10 mm of travel at a 10 mm lead, against a bound near 0.5 mm. An index pulse
homes an axis; it cannot compare `Y1` against `Y2`.

⚠⚠ **And the ground here is a different ground.** The `ZMC` manual requires that when the
high-speed differential port **or the encoder** is used, `DB26` pin 24 `GND` be tied to the
drive side. On a `PS100` that is **pin 23 (`内部 0V`)** — the internal 5 V supply's return —
**not `E0V` pin 43**, which §15.3's warning forbids bonding to the host. Two different grounds,
and the difference is the difference between working and damaged.

### Still open after this section

1. ⚠⚠ Was the vendor board's pulse wiring removed before the `ZMC` went on (§12.1)? Unchanged
   and still the most urgent — two line drivers on one differential pair is a fault that would
   already be in place.
2. ⚠ Which drives are on the other end. §15.3 makes this sharper, not softer: the `SON` pin,
   the `COM` scheme and the scale parameter all differ between `PS100` and Delta.
3. ⚠⚠ `PA11` (or `P1-44`/`P1-45`) against a ruler.
4. The `ATYPE` table row, to convert §15.6 from corroborated to confirmed.

⚠ **Standing residuals, because this section is entirely about a motion path:** `ATYPE` and the
scale parameter must be **byte-identical on `Y1` and `Y2`** — nothing detects racking. Both `Y`
couplings stay open until the per-side direction check is done; `NoControllerSideTravelLimit`
means nothing in software stops a wrong-direction move, and `PA20`'s factory `1` disables the
drive's own limits as well. A hand on the E-stop for the first home with couplings closed: it is
the only stopping mechanism this machine has, it is single-channel, and **it needs a person**.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person. This section reads manuals
and changes no hardware, so there is no `SAFETY-RESIDUALS.md` entry to precede it.

---

## 16. The controller is a `ZMC303X`, and the `ATYPE` table is read — 2026-10-16

Owner: the motion controller is a **`ZMC303X`** (not the `ZMC304X-1` this file assumed since
§11; its DB26 pin numbers in §11.2/§12 do not apply). Two sources on this PC settle what §14.3
and §15.6 left open:

- `ZMC303 Motion Controller User Manual V1.7.1.pdf` §3.9 (pp. 32–33): **three DB15 female axis
  connectors, each with a full differential encoder input.**
- RTSys 1.3.02 help, `RTBasic/270.html` (`ATYPE -- 轴类型`): the code table.

### 16.1 `ATYPE` codes (RTSys help)

| `ATYPE` | meaning |
|---|---|
| 0 | virtual axis |
| 1 | pulse + direction stepper or servo — **what the operator UI sets today** |
| 3 | quadrature encoder |
| **4** | **pulse + direction output + quadrature encoder input** — the mode for the Delta `-L` encoder outputs |
| 5 | pulse + direction output + pulse/direction encoder input |
| 7 | pulse + direction + `EZ` input only — ✓ §15.6's reading was right |

### 16.2 ZMC303X axis DB15 ↔ Delta ASDA-A2 `CN1`

| DB15 | signal | ↔ | `CN1` | signal |
|---|---|---|---|---|
| 1 / 9 | `PUL+` / `PUL−` | → | 43 / 41 | `PULSE` / `/PULSE` (line-driver input) |
| 2 / 10 | `DIR+` / `DIR−` | → | 36 / 37 | `SIGN` / `/SIGN` |
| 4 / 12 | `EA+` / `EA−` | ← | 21 / 22 | `OA` / `/OA` |
| 5 / 13 | `EB+` / `EB−` | ← | 25 / 23 | `OB` / `/OB` |
| 6 / 14 | `EZ+` / `EZ−` | ← | 50 / 24 | `OZ` / `/OZ` |
| 3 | `GND` (5 V return of pulse/encoder) | ↔ | 13 | `GND` |
| 7 | `IN24–26 / ALM` | ← | drive `ALRM` DO | ⚠ wiring of the DO side not established here |
| 15 | `OUT8–10 / ENABLE` | → | `SON` DI | ⚠ NPN/PNP still to check (§12.4) |

⚠ The `CN1` `PULSE`/`SIGN` pin numbers are the standard ASDA-A2 line-driver pins and must be
checked against the drive's own wiring diagram (§10) before any rewiring — this row was not
read off this machine. The encoder rows are §10's, read from Delta's catalogue.

### 16.3 What it gives, and what it still needs

- ✓ With `ATYPE = 4`, `MPOS` is the **drive's encoder**, not an echo of `DPOS`: real position,
  following error, and a Y1-vs-Y2 comparison that **detects racking**.
- ⚠ `P1-46` (encoder output pulses per revolution) must be set **identically on Y1 and Y2**,
  and `MPOS` scaled from it, or the comparison measures the setting instead of the gantry.
- ⚠ 17-bit incremental motors (§10): position is still lost at power-off — homing remains.
- ⚠ Racking stays **undetected** until the encoders are wired, `ATYPE = 4` is set on axes 1
  and 2, and a threshold is chosen and enforced in software.

### 16.4 Drive parameters read off the machine (owner, 2026-10-16)

| parameter | X | Y1 | Y2 | meaning |
|---|---|---|---|---|
| `P1-44` | 128 | 128 | 128 | electronic gear numerator |
| `P1-45` | 1 | 1 | 1 | electronic gear denominator → 1 280 000 × 1/128 = **10 000 command pulses/rev** |
| `P1-46` | — | 2500 | 2500 | encoder output pulses/rev → ×4 quadrature = **10 000 counts/rev** at the ZMC |

✓ Y1 and Y2 are byte-identical on all three, and command and encoder resolution coincide, so
with `ATYPE = 4` `DPOS` and `MPOS` are directly comparable. ⚠ The 500 pulses/mm the UI uses
implies 20 mm of travel per motor revolution — still unmeasured; a ruler settles it.

`webui-server.ps1` carries the encoder checks behind `gantry.y_encoders_wired` /
`gantry.x_encoder_wired` (default off): `ATYPE 4`, a per-axis following-error limit (3 mm) and a
Y1/Y2 racking limit (0.5 mm), each of which stops the ZMC axes and removes drive enable.

---

## ⚠⚠ 17. Why the controller does not know where the gantry is at power-on — 2026-10-17

Owner's report, in one line: *"when the machine is turned on, the controller cannot find the
gantry position."* The answer is already in this file in three separate places; it has never
been stated as one chain. `SAFETY-RESIDUALS.md` (2026-10-17) carries the safety half and was
written first, per `CLAUDE.md`'s standing rule.

### 17.1 The chain, end to end

| step | what holds a position | what happens at power-off |
|---|---|---|
| motor | `ECMA-C20604RS`, **17-bit incremental** (§10.3) | ✗ encoder count is relative; nothing is retained |
| drive | `ASD-A2-0421-L` in PT mode, a pulse counter | ✗ cleared |
| controller | `ZMC303X` `DPOS`, the pulses it has sent | ✗ `DPOS = 0` at boot, wherever the gantry stands |
| host | `machine-state.json` remembers the last `DPOS` | ⚠ a record of the past, not a measurement of now |

✓ Nothing in the chain is absolute. **This is not a fault to find; it is a sensor that is not
there.** Only an absolute (`A`-code) motor with a battery box, or a home switch the controller
can read, closes it.

### 17.2 ⚠⚠ The switches exist — on the wrong board

This is the part that makes the machine *worse* than it was, and it is §12.3 item 3 stated
plainly:

- The X / Y home and limit switches **are fitted on this machine** and terminate at the
  **vendor gantry board** (`192.168.1.116:1000`).
- The vendor's own `XY轴回零` button sent **`101g` to that board** (`udp-protocol.md` §10.29),
  and the board ran the homing cycle against those switches.
- Motion moved to the `ZMC` on 2026-09-26 (§11, §12). The switches did not move with it.
- ⚠⚠ So the `ZMC` — the only thing commanding the gantry today — **has no home signal of any
  kind**, and `autorun.bas` contains no `DATUM`, no `DATUM_IN`.

✓ That also closes the long-standing question behind the 2026-09-12 report that "the gantry
used to stop at the beginning and now does not". §12.2 recorded homing becoming this
project's problem. This is what that looks like from the operator's chair.

### 17.3 The three ways out, in the order they should be taken

| | needs | gives | repeatability |
|---|---|---|---|
| **a. switches on the `ZMC`** | re-land the existing X / Y home switches on `IN0`–`IN23`; one wire run, no new sensor | `DATUM()` per axis, a real homing cycle at every power-on | switch + creep speed, typically ±0.05 mm |
| **b. + the drive's index** | `OZ±` into the `ZMC`'s `EZ±` (DB15 6/14, §16.2), `ATYPE` 4 or 7 | the switch coarse, the `Z` pulse fine | one encoder count, but only within one revolution (≈20 mm) — needs (a) |
| **c. the top camera on the fixed mark** | nothing new; the mark and the camera scale are already taught | the datum recovered **with no motion**, whenever the mark is in the camera's field | the camera's own scale; and it is only as good as the manual corner reference it was taught from |

⚠ (c) is the one that works today, and it works only if the machine is **parked over the mark**
and nobody moves the gantry by hand while it is off. It is a way of carrying the existing
reference across a power cycle, not a way of measuring an absolute position.

⚠⚠ None of the three compares `Y1` with `Y2`. (a) with **two** switches, one per `Y` side, and
the `CONNECT` dropped for the last few millimetres, would square the gantry as well as home it —
that is a second decision, nothing here does it, and **racking stays undetected**.

### 17.4 What the software now carries

`webui-server.ps1`:

- `$homingCfg` — `method`, the `ZMC` input numbers, the `DATUM` modes, search and creep speeds,
  a travel bound, and the machine coordinates of the switches. ⚠ Every value is a placeholder;
  `method` starts at `"none"` and nothing is asserted as measured.
- `Get-HomingBlockers` — the reasons homing cannot run, as sentences the operator UI shows in
  place of a button that would only refuse.
- `Invoke-AxisDatum` — `DATUM_IN` / `SPEED` / `CREEP` / `DATUM(mode)` per axis, with the search
  bounded **both** by elapsed time and by watching `DPOS` against `search_max_mm`, and a
  `RAPIDSTOP` + safe state if either bound is reached. ⚠ Completion is judged by the axis
  finishing idle with `AXISSTATUS = 0`; the specific "datum completed" bit is not established
  on this unit. ⚠⚠ A datum input **stuck ON** is indistinguishable from a gantry already at
  home, and nothing here detects it — only the opposite failure, a switch that never makes,
  is caught.
- `/api/datum/home` and `/api/datum/recover-from-mark`, and the Persian explanation of both in
  the operator UI.

### ✓✓ 17.5 The sensors, identified by the owner — 2026-10-17

Owner, asked which home switches the machine has and where: **two**, both on the **right-hand
side** of the gantry.

| position | what it sees | the axis it homes |
|---|---|---|
| upper | **the head** reaching the end of the beam | **X** |
| lower | **the end of travel** of the right rail | **Y** |

✓✓ That is one home sensor per axis — exactly the two signals 17.3(a) needs, and they are
already on the machine. ⚠ An earlier reading in this thread took them for the two ends of one
rail; the owner's description corrects it, and the corrected reading is the better one.

⚠ What the machine still does **not** have: a second sensor at the opposite end of either axis
(so no end-of-travel limit the controller can enforce, in either direction, on either axis),
and **no sensor on the left-hand Y side** — so a homing cycle homes the gantry and cannot
square it. **Racking stays undetected.**

#### ✓ How they are mounted, and what each one actually tells the machine — owner, 2026-10-17

*"A piece of metal is fixed at the extreme right of the machine; when the gantry reaches it the
sensor fires, and that says where the gantry is and how much room it has each way. And when the
head travels right the other sensor fires, which says how far it can go left."*

✓ So **both references are at the right-hand extreme** — the `Y` flag at the right end of the
gantry's travel, the `X` flag at the right end of the beam. ✓ That agrees with the corner
reference the operator UI already uses (rear-right = `X` = stroke, `Y` = 0), so the two do not
contradict each other, and **the homing search runs rightward on both axes**.

⚠⚠ Which is the thing to get right first: with the search direction reversed, an axis runs
*left* instead, and no controller- and no drive-enforced travel limit exists to stop it. The
only thing that would is `Invoke-AxisDatum`'s own travel and time bound — software, in the
host. **The first home is taken with a hand on the E-stop.**

⚠ And the owner's *"how much room it has each way"* rests on two figures this project has not
measured: the strokes (`680` / `520` mm) and `500 pulses/mm`. The sensor gives an exact
**reference point**; the **distance remaining** from it is only as good as those two. One ruler
measurement after the first successful home settles both — and it is the same measurement §16.4
and `CAPABILITY-GAP.md` have been asking for since 2026-10-05.

#### ⚖ The home point looks like the **vendor's initial stop position** — a lead, 2026-10-17

Owner, approximate and to be measured exactly: the home point is *"about 12 cm in from the
extreme right, and about 15 cm to the left"*.

⚖ Those are the two numbers this project already holds. `smt_link::udp`'s `as_read()` carries
the vendor's **initial stop position** from `贴片机运行参数.txt` as **X `113.33` mm** and
**Y `135.00` mm** — the only two values the vendor scales before uploading them as `51…S` /
`52…S`. `11.33` cm and `13.50` cm against the owner's *"about 12"* and *"about 15"*.

✓ If that holds, it is worth more than a coincidence: `CLAUDE.md` has carried *"a gantry that
homes and does not know where to stop is exactly what its absence produces"* since the
ok-handshake push was found (§10.37). The sensors' home point being that same point would mean
the migrated figure can **be** `x_at_home_mm` / `y_at_home_mm`, and tomorrow's measurement is a
**check on migrated calibration** rather than a measurement from nothing.

⚠⚠ **Which number belongs to which axis is exactly what is not settled.** The owner's phrasing
pairs *12 cm* with travel in from the right and *15 cm* with travel to the left; the vendor's
file pairs `113.33` with **X** and `135.00` with **Y**. Swap them and both axes land ~22 mm
off their true home. The exact figures must come **named by axis**.

⚠ And measured from the mechanical end stop to the point where the sensor **just fires**, not
to where the flag sits — those differ by the width of the flag, which on a 5 mm slot sensor is
not nothing.

⚠ The migrated `113.33` mm was read from a file whose scale was `100 pulses/mm`, where this UI
now uses `500`. The **millimetre** figure is what is being compared, so the scale does not enter
the comparison — but it does mean a match here says nothing about which pulse scale is right.

⚠⚠ **And `x_at_home_mm` is a machine coordinate, not a distance from the end stop.** If the X
sensor fires `113.33` mm in from the right and the corner reference calls the rear-right corner
`X = 680`, the value to write is `680 − 113.33 = 566.67` — so **the unmeasured stroke enters the
arithmetic**. Even a perfectly correct `113.33` yields an unverified coordinate until the stroke
is confirmed. The same applies to Y, where the corner reference calls that end `Y = 0` and the
value is the offset itself.

⚠ The owner's position, 2026-10-17: *"if these numbers were in the factory file then it is
certain."* ⚖ What is certain is that the **vendor's software sent** them as the initial stop
position. What is not is that this is the point where the **sensor fires** — the vendor board
may have homed on the switch and then moved to this coordinate, and the file cannot distinguish
the two. `as_read()`'s own comment is the rule this project set itself: *"Read, not measured,
like everything else from that file."* The measurement is being taken anyway, so the file is
used as the **prediction** and the ruler as the **confirmation**; nothing is written into
`machine-state.json` before that.

⚠ Owner's chosen inputs, 2026-10-17: **`IN10`** and **`IN16`**. ✓ Clear of `IN0`/`IN1` (§18.2's
position latch). ⚠ They sit on **two different 10-pin blocks** (`IN8`–`IN15` and `IN16`–`IN23`),
each with its own pair of `EGND` pins. ⚠⚠ Which input is X and which is Y is **not written into
`machine-state.json` from this paragraph** — it is written after `/api/io/inputs` has been read
on the machine with a flag in each slot (§18.5).

#### Part: `AOMINGGS` `EE-SX672-WR`, four wires

A clone of the Omron `EE-SX67` slot photomicrosensor. The owner confirms a four-core lead in
**pink, brown, blue, black**, which is the Omron series' own colour code:

| wire | function |
|---|---|
| brown | `+V`, 5–24 VDC |
| blue | `0V` |
| black | output — **NPN open collector**, 100 mA max |
| pink | `L` terminal, mode select: **open = dark-ON**, tied to **brown** = light-ON |

⚠⚠ The pink `L` wire must **never** go to `0V`. Unused, it is cut at the base and insulated,
or it picks up noise (Omron's own note).

Planned wiring to the controller: brown → `+24V`, blue → `0V` common with the `ZMC`'s input
common, black → one of `IN0`–`IN23`, pink open.

⚠⚠ **Two things are checked with a meter before anything is connected**, because this is a
clone and not the Omron part, and because a third-party listing of this very model number
calls it PNP while Omron's own ordering table puts it in the NPN column (the `-P` suffix is
Omron's PNP variant):

1. Power the sensor from 24 V, put a flag in the slot, and see whether **black** goes to
   **blue** (NPN, sinking) or to **brown** (PNP, sourcing).
2. The `ZMC303X`'s own input type — sinking or sourcing — and its input common. §15.1
   established the `ZMC`'s general *outputs* are NPN; its **inputs are not established in
   this record at all**, and the `IN0`–`IN23` range quoted throughout this file is the
   **`ZMC304X`/`306X`** figure (`MOTION-CONTROLLER-SELECTION.md`), not the `ZMC303`'s — a
   three-axis unit does not necessarily carry twenty-four inputs. The answer is in
   `ZMC303 Motion Controller User Manual V1.7.1.pdf`, which is on the machine PC and **not
   in this repo**; §16 already cites its §3.9 for the axis connectors.

✓✓ **Model confirmed by the owner, 2026-10-17: `ZMC303X`.** That settles the three-way
disagreement this file carried — §16's `ZMC303X` (owner, 2026-10-16), the `ZMC304X-1` assumed
from §11 onward, and the `ZMC-403X-1` recorded on 2026-10-05. ⚠ Every `DB26` pin table in §11.2
and §12 was written for the `ZMC304X-1` and **does not apply**; §16.2's `DB15` table is the one
written for this unit.

Once both are answered, `homing.x_datum_in` and `homing.y1_datum_in` in `machine-state.json`
take the two input numbers and `homing.method` becomes `"switch"`.

### Still open after this section

1. ✓ ~~Where do the X / Y home switches terminate, and what type are they?~~ **Answered in
   §17.5** for the type and the roles. ⚠ Where their leads terminate **today** (presumed the
   vendor gantry board) is still unconfirmed, and the vendor board loses them when they move.
2. ⚠⚠ The two meter checks in §17.5 — sensor output polarity, and the `ZMC`'s input type.
3. ⚠ The `DATUM()` mode table and the completed-datum status bit, from the RTSys help, checked
   against this unit.
4. ⚠ The search direction and the machine coordinate of each sensor (`x_at_home_mm`,
   `y_at_home_mm`), measured once against a corner reference.
5. ⚠ `500 pulses/mm` against a ruler — unchanged from §16.4, and it scales every homed
   coordinate.

⚠ **Standing residuals, because this is a motion path:** a homing search is an unbounded move
on a machine where no controller and no drive enforces a travel limit; the bounds added here
are software, in the host that could itself be at fault. Single-channel safety wiring, no
external device monitoring, no guard interlock, and **the E-stop needs a person** — a hand on
it for the first home.

---

## ✓✓ 18. The controller hardware manual, in the repo's hands at last — 2026-10-17

Owner supplied `ZMC304X306X 运动控制器硬件手册 V1.3` (Zmotion). This is the **first controller
hardware manual this project has held**, and it closes questions §12.4 and §17.5 left open —
and reopens one §16 thought settled.

### ✓✓ 18.1 The general inputs are **sinking**, and an NPN sensor wires straight in

§2.2.4 (p. 7) gives the input circuit, and it is unambiguous: a filter, then an optocoupler
whose far side is tied **through a resistor to `E24V`**; the `IN` pin is the near side, and the
diagram shows the external switch connecting **`IN` to `EGND`**.

So the input is **internally pulled up to 24 V and made active by pulling it down to `EGND`**:
sinking, 漏型, NPN. ✓✓ **An NPN open-collector sensor's output wire goes directly to the input
pin, with no resistor and no level converter.** That is exactly what the `EE-SX672-WR` in §17.5
is — if it reads NPN on the meter.

| the home sensor's wire | goes to |
|---|---|
| brown `+V` | `E+24V` (the controller's own supply terminal, so the grounds are common) |
| blue `0V` | `EGND` |
| black output | the chosen `INn` |
| pink `L` | **open** (dark-ON), cut back and insulated — ⚠⚠ never to `0V` |

### ✓ 18.2 Where the inputs are, and one to avoid

§2.2.4.1–3: three 10-pin terminal blocks, each starting with **two `EGND` pins**, then
`IN0`–`IN7`, `IN8`–`IN15`, `IN16`–`IN23`. ✓ They are **silkscreened on the board** (layout
p. 4), so the terminal is read off the unit itself and needs no manual.

⚠ `IN0` and `IN1` carry a second function — **锁存 A / 锁存 B**, the hardware position latch.
Leave them free: a latch input captures an axis position at the signal edge, which is a
*better* home than a `DATUM()` creep, and spending them on an ordinary switch throws that away.
Use something from `IN2` upward.

✓ §2.2.8: **each axis connector carries one more general input** (`IN24`–`29`, pin 2,
"suggested: drive alarm") **and one more general output** (`OUT12`–`17`, pin 3, "suggested:
drive enable").

### ✓ 18.3 §15.1 confirmed from the manual, and §12.4's enable question answered

§2.2.5's output circuit is an optocoupler driving a **MOS transistor whose source is `EGND`**,
with a freewheel diode to `E24V` — a **low-side switch**. ✓ That is `NPN` / sinking, exactly as
§15.1 concluded from the seller's drawing, now from the vendor's own manual. ⚠⚠ §12.4 asked
"whether the `ZMC`'s outputs are `NPN` or `PNP` is recorded nowhere in this repo" — **it is
recorded now**: sinking, and the drive's `SON` is wired from `+24V` through the `ENABLE` pin
down to the controller.

### ⚠⚠ 18.4 And it reopens the model question §16 closed

§2.2.8's axis connector is a **26-pin DB26**: `EGND 1`, `IN24-29/ALM 2`, `OUT12-17/ENABLE 3`,
`EA− 4`, `EB− 5`, `EZ− 6`, `+5V 7`, `DIR+ 9`, `GND 10`, `PUL− 11`, `GND 13`, `OVCC 14` (+24 V
out), `EA+ 17`, `EB+ 18`, `EZ+ 19`, `GND 20/21`, `DIR− 22`, `PUL+ 23`, `GND 24`.

⚠⚠ **That is §11.2's table, the one §16 declared inapplicable.** `PUL+ 23` / `GND 24` is the
pair the owner metered at 5 V on 2026-09-26. §16 recorded the unit as a **`ZMC303X`** with
**three DB15** axis connectors, on the owner's word and a `ZMC303` manual on the machine PC;
the owner confirmed `ZMC303X` again on 2026-10-17 — and then supplied the `304X/306X` manual.

### ✓✓ 18.5 Settled by the wiring that already works — 2026-10-17 (owner)

Owner, asked to count the pins: *"the wiring did not change at all from the `304X-1` — I used
the same `DB26`, the same connector with the same pin numbers, and it answered and it works."*

✓✓ **So the connector and its pin numbering are `DB26` as §11.2 and §2.2.8 give them**, and
that is established by a **working pulse path** rather than by a document: the drive turns, in
both directions, on those pins. This manual is the one that describes this unit's I/O.

Consequences, and the one limit of what this proves:

- ✓✓ The unit has **`IN0`–`IN23` on three 10-pin blocks**, plus one general input per axis
  connector. §17.5's rewire has its input count, and §18.1's wiring is the right wiring.
- ⚠⚠ **§16.2's `DB15` ↔ `CN1` table is superseded** and was never what this machine was
  wired to. It stays on the record as a reading that was overtaken, not as a map to follow.
- ⚠ What this does **not** establish is the nameplate. The owner has said `ZMC303X` twice;
  what is proven is the connector, not the model number printed on the case. No conclusion
  about the model is drawn here beyond the I/O, and nothing needs one.

#### How the input number gets settled without a pin table at all

`/api/io/inputs` reads every input live and is **read-only** — it sends no motion command,
needs no arm and energises nothing. Wire a sensor, read, put a flag in its slot, read again:
the input that changed is the one, and the direction it changed in is the sensor's polarity.
That answers both of §17.5's meter questions at once, at no risk, and it is what the operator
UI's "پیدا کردن شمارهٔ ورودی سنسور" panel does.

⚠ `homing.x_datum_in` / `y1_datum_in` stay `null` until that read has actually been taken on
this machine. A plausible input number is still a guess, and a guessed datum input is an axis
searching for a switch that is not on that pin.

⚠ **Standing residuals, because this section is read in support of a motion path:** nothing in
it changes the machine. Single-channel safety wiring, no external device monitoring, no guard
interlock, and **the E-stop needs a person**. Racking is undetected; no controller- or
drive-enforced travel limit exists at either end of either axis. `SafetyResidual::AS_BUILT` is
unchanged, and this section reads a manual and changes no hardware, so there is no
`SAFETY-RESIDUALS.md` entry to precede it.

### 17.6 The planned sensor wiring, off the controller's own manual (2026-10-17)

The owner asked for the input numbers and a colour-by-colour map, and said he would wire it
exactly as given. Taken from `ZMC304X306X 运动控制器硬件手册` V1.3 §2.2.4 and the board
drawing on p. 4 — both sensors on the block the board prints as `IN8`…`IN15`, so both inputs
and both returns land on one connector:

| wire | sensor | to | pin of that block |
|---|---|---|---|
| black | upper (head at the end of the beam → **X**) | `IN10` | 5 |
| black | lower (end of the right rail → **Y**) | `IN11` | 6 |
| blue | upper | `EGND` | 1 |
| blue | lower | `EGND` | 2 |
| brown | both | `+24 V` of the supply that feeds the controller | — |
| pink | both | left open and insulated (dark-ON) | — |

✓ **The input circuit is sinking**, read off the figure in §2.2.4: inside the controller the
opto is pulled through a resistor to `E24V` and the external switch connects `IN` to `EGND`.
So the sensor's NPN open-collector output lands directly, with no resistor and no level
converter. ⚠ A PNP sensor on such an input simply never activates; it is not destroyed.

⚠ `IN0` / `IN1` are kept free: they are the hardware position latch (锁存 A/B), which captures
an axis position at the signal edge and would make a better home than a `DATUM()` creep.

`homing.x_datum_in = 10` / `y1_datum_in = 11` are now written in `machine-state.json` as the
**planned** wiring. ⚠ `homing.method` stays `"none"`, so `/api/datum/home` still refuses: the
numbers are confirmed by an `/api/io/inputs` read on the machine (pass metal through the slot,
see which input changes), not by this table.

### 17.7 The vendor's initial stop position, carried as the factory default (2026-10-17)

Owner: *"put the factory default in, I will give you the exact one tomorrow, because the
factory figure counts as real for now."* So `homing.x_stop_from_home_mm = 113.33` and
`y_stop_from_home_mm = 135.00` now sit in `machine-state.json`, from `贴片机运行参数.txt` via
`smt_link::udp`'s `as_read()` (11333 / 13500 pulses at that file's 100 pulses/mm).

⚠⚠ **They are not `x_at_home_mm` / `y_at_home_mm`, and that distinction matters tomorrow.**
These two are where the vendor *parked* the gantry after homing — X 113.33 mm in from the
right end. `x_at_home_mm` is a machine **coordinate** of the point where the **sensor fires**,
which needs the frame's origin as well, i.e. the stroke. They stay `0.0`.

⚖ The owner's own reading off this console with the gantry parked there
(`gantry.park_x_mm 557.0`, `park_y_mm 118.1`) agrees on X to ~0.3 mm against a ~670 mm stroke,
and differs on Y by ~17 mm. ⚠ Nothing applies either figure yet — a post-home park move needs
a home first, and that needs the sensors on the ZMC.

### 17.8 A third sensor, at the left end of the beam (owner, 2026-10-17)

Owner: there is another sensor at the **top-left end of the gantry**, unmarked — no brand, no
model — with **two wires**, almost certainly sensing that the **head has reached the left end
of the beam**. He suspects the existing loom was terminated on these sensors and will trace it.

⚖ Two wires is normally a **dry contact** (microswitch or reed): no 24 V, one wire to the
input and the other to `EGND`. The alternative is a 2-wire DC proximity sensor, which is
polarised and must sit in the supply line. ⚠ The two cannot be told apart by looking, so the
owner meters the pair with the power **off** (continuity while passing metal) before anything
is connected. If it is a dry contact, the NO/NC state at rest decides whether the input reads
inverted.

✓ **Why it matters beyond homing.** X has had a sensor at the right end only, so the axis had
a home but no travel limit. With both ends sensed, this input can be assigned as the
controller's own limit — the manual states plainly that the positive/negative limit and origin
signals may be mapped to any input (`轴正负限位信号口/原点信号口可以随意配置为任何输入口`,
§1 feature list). That would put a stop between a wrong target and the mechanical end stop
that does not depend on this software being correct.

⚠⚠ **It closes nothing on Y.** Y still has one end sensed and nothing compares Y1 with Y2, so
`SafetyResidual::NoControllerSideTravelLimit` stands for Y, racking stays undetected, and the
single-channel E-stop still needs a person's hand.

Planned input if it proves a dry contact: `IN12` (pin 7 of the `IN8`…`IN15` block), return on
the `IN16`…`IN23` block's `EGND` pin 1, since that block's own two `EGND` pins carry the blue
wires of the two `EE-SX672-WR` sensors. ⚠ Nothing is written to config for it yet.

#### 17.8a Identified: `PIC MS-324/988`, a reed sensor (owner, 2026-10-17)

✓ The third sensor is a **`PIC MS-324`** — a flatpack **magnetic reed** sensor, a dry contact
in a package, not an optical or proximity device (distributor listings: Conrad 503528 /
Bürklin 30g4703; the `-3` variant is 1 N/O contact, 1 A, 10 W). That settles the two-wire
question: **no supply, no polarity**, one wire to the input and one to `EGND`.

⚠ **It is actuated by a MAGNET, not by a metal flag.** The meter check is done with a magnet,
and a magnet must therefore be fitted on the head or the gantry — this is a different
detection principle from the two `EE-SX672-WR` slot sensors, which see metal. The earlier note
in §17.8 saying "pass metal" applies to those two, not to this one.

⚠ A reed contact bounces and is less repeatable than the optical slot sensors, so this one is
for a **travel limit**, where a few milliseconds of bounce costs nothing — homing stays on the
two optical sensors. ⚠ Its rest state (N/O vs N/C) is still to be confirmed with the magnet,
and that decides whether the input reads inverted.

✓✓ **Confirmed from the seller's spec sheet** (owner-supplied photo, 2026-10-17), which
settles the rest state without a meter:

| | |
|---|---|
| switch type | `常开式` — **normally open**; the note states the contact is open when no magnet is near |
| switching | < 200 V DC/AC, < 0.5 A; load < 1 A, < 10 W; contact resistance 100 mΩ |
| sensing distance | **1–40 mm**, depending on the magnet |
| life | 1 000 000 operations |
| leads | 2 × `UL1007` AWG24, 300 mm, no polarity |
| body | 23 × 14 × 14 mm, supplied as a **pair**: sensor block + magnet block |

✓ So the input reads straight, with no inversion: closed = the head is at that end.

⚠ **The 1–40 mm sensing distance is why this is a limit and not a home.** It asserts over a
wide span, which is exactly what a travel limit wants and exactly what a datum does not. The
two optical slot sensors keep the homing job.

✓ **Both halves are fitted** (owner, 2026-10-17): the reed block at the left end and its
counterpart on the head, the latter with **no wire on it** — which is correct, the magnet
half is passive and has no leads. So the only cable to run is the reed's own pair. ⚠ What is
not yet checked is that the two pass close enough (the sheet allows 1–40 mm, magnet
dependent) as the head arrives. ⚠ 10⁶ operations is ample for a limit that rarely trips, and not for anything
actuated every cycle.

#### 17.8b A SECOND magnetic sensor, and the wiring given for both (owner, 2026-10-18)

Owner, asked for the colour-by-colour map: *"there are two magnetic sensors"*. This repo has
carried **one** since §17.8a — the `PIC MS-324/988` reed at the top-left end of the beam. A
second is new information and **where it is mounted is not yet stated**.

✓ **It does not block the wiring**, because a reed is a dry contact: two leads, no supply, no
polarity, one lead to an input and one to `EGND`. The same pair of wires is correct wherever
the sensor turns out to be, so both can be run now and **named afterwards** by the read-only
`/api/io/inputs` scan — which is how the input number is established in this project anyway
(§17.7), never by typing a number into a file.

⚠ Which axis and which end each reed guards decides what it is *used for*, and nothing is
written to config until the scan says which input is which. ⚠ A reed bounces, so neither is a
datum: homing stays on the two optical sensors (§17.8a).

**The complete map given to the owner on 2026-10-18.** Both optical sensors on the block the
board prints `IN8`…`IN15`; both reeds on the next two inputs of that same block, with their
returns on the `IN16`…`IN23` block's `EGND` pins, because this block's own two `EGND` pins are
taken by the optical sensors' blue wires. All `EGND` pins are common.

| sensor | lead | to | pin |
|---|---|---|---|
| optical upper — head at the right end of the beam (**X home**) | black | `IN10` | 5 |
| | blue | `EGND` | 1 |
| | brown | `+24 V` of the controller's own supply | — |
| | pink | **open, insulated** | — |
| optical lower — gantry at the end of the right rail (**Y home**) | black | `IN11` | 6 |
| | blue | `EGND` | 2 |
| | brown | `+24 V` of the controller's own supply | — |
| | pink | **open, insulated** | — |
| reed 1 (`MS-324`, left end of the beam) | either lead | `IN12` | 7 |
| | other lead | `EGND`, `IN16`…`IN23` block | 1 |
| reed 2 (position not yet stated) | either lead | `IN13` | 8 |
| | other lead | `EGND`, `IN16`…`IN23` block | 2 |

⚠⚠ **The pink lead never goes to `0 V`.** Open is dark-ON, which is the mode this wiring
assumes; tied to blue it would select the opposite output state and the homing search would
read inverted.

⚠⚠ **No 24 V on a reed.** Its contact is rated < 0.5 A and it is a switch, not a sensor with
a supply — putting it across 24 V and `EGND` is a short through the contact.

⚠ `IN0` and `IN1` stay free (hardware position latch, §18.2).

⚠ Wiring is done with the controller and the 24 V supply **off**, and nothing here energises a
servo or commands motion. The first homing cycle after the scan confirms the inputs is run
with a hand on the E-stop (`docs/SAFETY-RESIDUALS.md` 2026-10-17, third entry).

#### 17.8c Both reeds placed, and what that does for Y (owner, 2026-10-18)

The owner described all four sensors by mounting. Written out, because *which part each one
is bolted to* decides what it can see:

| sensor | the part it is ON | the part its target is ON | so it senses |
|---|---|---|---|
| optical, upper | fixed | the **head** | head along the beam → **X home** |
| optical, lower | fixed | the **gantry** | gantry along the rail → **Y home** |
| reed, front of the gantry, right side | the **gantry** (moves) | magnet on the **machine body** (fixed) | gantry travel → **Y, far end** |
| reed, left of the gantry, at the top | the **gantry** (moves) | magnet on the **head** (moves in X) | head at the left end → **X, far end** |

✓ The two optical sensors are confirmed as already recorded (§17.5): upper sees the head,
lower sees the gantry. No change to `IN10` / `IN11`.

✓✓ **The input map given in §17.8b stands unchanged** — the left-end reed is `IN12` and the
front reed is `IN13`, which is the assignment already sent. Nothing needs rewiring.

### ⚖ What this changes: Y may have both ends sensed for the first time

§17.8 could only claim this for X. If the lower optical sensor is at the **rear** of the Y
travel — which is what the operator console's rear-right corner reference has always assumed
(X = stroke, Y = 0) — then the front reed sits at the **opposite** end, and Y gains an end
stop the controller can enforce on `IN13`, exactly as X gains one on `IN12`. The manual allows
either: `轴正负限位信号口/原点信号口可以随意配置为任何输入口`.

⚠ **Stated as conditional because this project has not established that the Y home sensor is
at the rear rather than the front.** Two sensors on the same axis at the same end would give
Y no limit at all, and the difference is not visible from the description. The `/api/io/inputs`
scan settles it in the same pass that names the inputs: trigger each by hand and watch which
input changes, then drive nothing until both ends are accounted for.

⚠⚠ **It does not touch racking.** Both Y sensors — home and limit — see the gantry as one
body. Nothing compares `Y1` against `Y2`, there is still no sensor on the **left Y side**, and
`SafetyResidual::AS_BUILT` is unchanged. A limit at each end of Y stops the gantry running
into its end stop; it cannot tell that the gantry arrived there twisted.

### ⚠ Both reed cables move

Both reeds are bolted to the **gantry**, so unlike the two optical sensors their cables travel
with it over the full Y stroke. The spec sheet gives 300 mm `UL1007` AWG24 flying leads
(§17.8a), which does not reach the controller from a moving gantry: each pair is extended and
routed through the drag chain with slack for the whole stroke, not pulled taut at one end of
travel. ⚠ A reed's two leads have no polarity, so an extension cannot be joined the wrong way
round — the failure mode here is mechanical, not electrical.

#### 17.8d Y home is at the rear — and the datum switch IS the end of travel (owner, 2026-10-18)

Owner, answering §17.8c's one open question: *"the Y home is at the rear — it goes to the
rear-right exactly, they put a piece of metal there, the sensor reaches it and the travel is
finished, the far extreme right, the last place the gantry can go."*

✓ **§17.8c's condition is met.** The lower optical sensor is at the **rear** of Y, so the
front-of-gantry reed is at the **opposite** end. Each axis now has a sensor at both ends:

| axis | one end | other end |
|---|---|---|
| X | optical upper, right end of the beam — **home** | reed, left end — limit (`IN12`) |
| Y | optical lower, rear — **home** | reed, front — limit (`IN13`) |

### ⚠⚠ The consequence nobody asked for: the datum has no overtravel margin

The owner's sentence says more than where the sensor is. *"The sensor reaches it and the
travel is finished"* means the home switch sits at the **mechanical extreme** — there is
little or no travel beyond it. A homing cycle normally wants room past the switch to
decelerate into; here there may be none, so:

- ⚠⚠ **The approach must be slow enough to stop within whatever margin exists**, and that
  margin is unmeasured. `Invoke-AxisDatum` sets `SPEED` and `CREEP`; the creep figure stops
  being a tuning preference and becomes the thing standing between the search and the end
  stop. Neither value is validated on this machine.
- ⚠⚠ **An overshoot has nothing to catch it.** The software travel-and-time bound in
  `Invoke-AxisDatum` is still the only limit, and it is in the host that would be at fault.
  First home with a hand on the E-stop (`docs/SAFETY-RESIDUALS.md` 2026-10-17, third entry).

### ⚠ So home and limit must not be the same input

Because the home switch is also physically the end of travel, it is tempting to configure
that input as both the origin and a limit. **Do not**: the controller would trip its own
limit during every homing cycle, which is a fault and not a datum. The assignment that
follows from this section is one job per input — rear optical = **origin** for Y, front reed
= **limit** for Y; right optical = **origin** for X, left reed = **limit** for X. The ZMC
allows any mapping (`轴正负限位信号口/原点信号口可以随意配置为任何输入口`), which is exactly
why the choice has to be made deliberately.

### Residuals unchanged

⚠ Both ends of both axes being *sensed* is not a limit being *enforced*. Nothing is wired to
the `ZMC` yet, no input is configured as a limit, and
`SafetyResidual::NoControllerSideTravelLimit` therefore stands for both axes. It is retired
when the wiring is in, the scan has named the inputs and the limits are configured — recorded
in `docs/SAFETY-RESIDUALS.md` first, per `CLAUDE.md`.

⚠⚠ **Racking is untouched.** Both Y sensors see the gantry as one body, nothing compares `Y1`
with `Y2`, and there is still no sensor on the left Y side. `SafetyResidual::AS_BUILT` is
unchanged.

#### 17.8e The park is a move FROM home — and the owner's two figures are swapped against the file (2026-10-18)

Owner: *"it goes there, you get the zero point, then it comes forward about 11 cm per the
factory documentation, which is correct, and 13 cm to the left."*

### ✓✓ The useful half: the stop position is relative to the datum

This settles what §17.7 could only suspect. The vendor's sequence is **home, then move** —
the initial stop position is an offset **from the home point**, not a coordinate in an
absolute frame. That matters because §17.6 recorded the unmeasured stroke entering the
arithmetic of `x_at_home_mm`: it does not enter *this*. A post-home park can be commanded as
a relative move the moment the switches are wired, with no stroke measurement and no verified
machine origin. One dependency removed, and not by measuring anything.

### ⚠⚠ The other half: which number goes on which axis is now contradicted, not confirmed

Taking the geometry as this repo has it — X runs along the beam (left/right, the head moves),
Y runs along the rails (front/rear, the gantry moves) — the two readings do not agree:

| | travel **forward** (Y, from the rear home) | travel **left** (X, from the right home) |
|---|---|---|
| `贴片机运行参数.txt` via `as_read()` | `Y = 135.00` mm = **13.5 cm** | `X = 113.33` mm = **11.33 cm** |
| owner, 2026-10-18 | **about 11 cm** | **about 13 cm** |

⚠⚠ **They are transposed.** The owner's sentence pairs *forward* with the figure the file
pairs with *X*, and *left* with the figure the file pairs with *Y*. This is exactly the swap
§17.6 warned about — the two differ by 21.67 mm, so getting it backwards puts the park ~22 mm
out on **both** axes, which on this machine is many feeder pitches.

⚖ The owner's own words are *"per the factory documentation, which is correct"*, i.e. he
reads his description as agreeing with the file. Under this repo's axis mapping it does not,
so one of three things is true and the repo cannot choose between them:

1. the cm figures are from memory and approximate, and the file's pairing stands;
2. the **vendor's** `X` in that file is the front/rear axis, i.e. its axis naming is not ours;
3. this repo has the beam and rail axes the wrong way round.

⚠ Nothing is changed in config on the strength of this. `homing.x_stop_from_home_mm = 113.33`
and `y_stop_from_home_mm = 135.00` stay as they are, from the file, because a figure from a
file beats a figure recalled in centimetres — and because changing them would make the error
silent either way.

### How it gets settled, at no cost

It settles itself on the first homed park: home, move the recorded offsets, then put a ruler
on the two gaps. One measurement — the distance from the rear end stop to where the gantry
sits — distinguishes 110 mm from 135 mm with no ambiguity at all. ⚠ Until then the park
position is **one of two values 22 mm apart**, and the operator UI should not present it as a
taught position. Noted alongside the `x_at_home_mm` / `y_at_home_mm` placeholders, which are
unaffected: they are machine coordinates and still need the stroke.

#### 17.8f The home switches go on `IN0` / `IN1` — decided before the wiring (2026-10-18)

Owner: *"say right now which is better and write the program for it, so I do the correct
wiring — there is no time to come back later and change it."* A fair constraint, and it
changes which way to be wrong: an input choice that is merely *fine* today but closes a door
is worse than one that is identical today and leaves it open.

### The choice

**Both home sensors move from `IN10` / `IN11` to `IN0` / `IN1`.** The two reed limits take
`IN2` and `IN3`, so all four land on the block the board prints `IN0`…`IN7`.

### Why, and why it is low-regret rather than clever

§18.2 recorded `IN0` / `IN1` as carrying a second function — **锁存 A / 锁存 B**, the hardware
position latch — and said to leave them free rather than spend them on a switch. That advice
is **inverted here, deliberately**, and the reasoning is worth stating because it reads like
a contradiction:

- A latch input is still an **ordinary input**. `DATUM()` on `IN0` behaves exactly as on
  `IN10`, so **today the two wirings are indistinguishable**. Nothing is risked.
- The latch captures the axis position **at the signal edge, in hardware**. That is a better
  datum than a creep, and it is better *specifically here*: §17.8d established that the home
  switch sits at the mechanical extreme, so the creep pass this machine most wants to avoid
  is exactly the one `DATUM()` requires.
- Nothing else on this machine needs an on-the-fly position capture. "Leave them free" was
  advice to reserve them for the best available use, and homing **is** that use.
- The cost of being wrong is asymmetric. Home on `IN0`/`IN1` and never building the latch
  path loses nothing. Home on `IN10`/`IN11` and later wanting the latch costs a rewire on a
  machine whose owner has just said there is no second visit.

### ⚠ What is NOT being claimed

**No latch homing is written, and none is promised on a date.** This repo holds exactly one
line about the latch — a sentence from the manual's feature list, quoted in §18.2. There is
no documentation here of the register names, of how many latch channels exist, or of whether
two axes can latch independently. Writing a motion routine against guessed register names,
for a search that is already an unbounded move (§17.8d), is precisely what this project does
not do. The latch chapter gets read first; until then `/api/datum/reset` uses `DATUM()` on
these inputs exactly as before.

### What changed in code

`webui-server.ps1`: `homing.x_datum_in = 0`, `y1_datum_in = 1`, and the two reed limits
recorded as `x_limit_in = 2` / `y_limit_in = 3`. ✓ Every guard on these fields is a
`$null -eq` test, so the value `0` passes correctly where a truthiness test would have read
it as unset — checked at all nine use sites.

⚠ They remain **PLANNED**. `homing.method` stays `"none"` and `/api/io/datum-check` still has
to see each input change on the machine before switch homing turns on; moving the numbers
changes nothing about that gate. ⚠ `x_limit_in` / `y_limit_in` are **read by nothing** — no
input is configured as a controller-side limit, so `SafetyResidual::NoControllerSideTravelLimit`
stands for both axes.

#### 17.8g Reset as the owner described it, and four defects it would have hit first (2026-10-18)

Owner, with both sensors wired to the `ZMC`: *"It doesn't matter where the gantry is: when we
press home, it first goes and finds the rear sensors, goes slower, then comes forward and
stops on home."* Logged first in `docs/SAFETY-RESIDUALS.md` (2026-10-18).

### The cycle `/api/datum/reset` now runs

| step | what | bounded by |
|---|---|---|
| 1 | every nozzle up (`102w`, as the vendor's reset did) | fixed 3 s; the head board acknowledges nothing |
| 2 | X to its sensor at the right end at 20 mm/s, then `CREEP` (2 mm/s) back off it — `DATUM(4)` | wrong-way stop at 3 mm, travel ≤ stroke + 20 mm, time |
| 3 | Y to its sensor at the rear the same way, Y2 following Y1 | the same three |
| 4 | that corner named in the corner frame: X = stroke − `x_home_gap_mm`, Y = `y_home_gap_mm` | — |
| 5 | out to the factory stop position: X 113.33 mm left, Y 135 mm forward → X 566.67, Y 135 | checked inside the soft limits before step 1 |

A search that **starts on its sensor** first moves off it inward (≤ `sensor_escape_max_mm`,
30 mm) until the input clears. STOP and disarm from the page are served throughout.

### ⚠⚠ The four defects, none of which had reached the machine

1. **Wrong search direction.** Both modes were a typed `3`. ZMotion's own example describes
   `datum(3)` as searching **forward**; both homes are in the **negative** controller
   direction (X: `x_sign = −1`, right = `−DPOS(0)`; Y: rear = `−DPOS(1)`). Both axes would have
   searched away from their sensors into the far end stops. The mode is now derived from
   `x_home_dir` / `y_home_dir` (the end the sensor is at) and the axis sign. ⚠ Mode 4 as the
   reverse search is **inferred** from the same pattern (it is the Trio convention ZBasic
   copies); the wrong-way guard is what makes that inference cost 3 mm if it is wrong.
2. **Wrong active level.** The `ZMC` treats an origin input as **active when OFF**
   (ZMotion: *ZMC控制器输入OFF时,认为有信号输入*). The `EE-SX672` with its pink lead open is
   **dark-ON**: the input goes ON when the flag is in the slot. Sent as written, `DATUM()`
   would have seen "home" everywhere except at home. The sensor check now records the level
   each input reads while blocked; the search sets `INVERT_IN` from it, for the search only.
3. **Wrong frame for X.** `x_at_home_mm = 0.0` put X = 0 at the right-hand end. The soft-limit
   rule lets a jog run "inward" toward 20 mm, which from X = 0 is `X+` — into the end stop.
   Replaced by `x_home_gap_mm` / `y_home_gap_mm` (end stop to the point where the sensor
   clears; 0 until measured) in the frame the corner reference always used.
4. **Defaults that could not change.** The server writes the whole homing block to
   `machine-state.json` on every sync and read every field back, so the committed file's
   `IN10` / `IN11`, mode 3 and 40 mm/s would have overridden this code silently. Input numbers
   and polarity now load only once confirmed on the machine; modes and speeds do not load.

### ⚠⚠ Y2 and the zeroing of Y1 — measured at arm, not assumed

`DATUM()` zeroes Y1's position when it finds the switch, with Y2 linked to Y1 by `CONNECT`.
Nothing in this repo says whether `CONNECT` takes a **redefinition** of the driving axis as
motion. If it does, Y2 would be driven by the whole search distance with Y1 standing still.
At every arm, with `WDOG=0`, the server moves Y1's counters by 100 pulses and back and watches
Y2's commanded position (`Test-LinkFollowsRedefinition`). Y2 moved → Y homing refused. The
counters are no longer written with the link in place anywhere (`Set-GantryCounters`).
⚠ It tests a counter write, not `DATUM()` itself — the nearest thing measurable with the
drives off.

### The sensor check, in one press

The page records the inputs with the sensors clear, then polls while the operator holds a
finger in the upper slot, waits for the hand to come out, and does the same for the lower one.
Same proof as before — exactly one input changed and it was the named one — plus the polarity.
A sensor found on one other, unused input has that number adopted **unconfirmed** and is
checked again (the change pushed to this branch alongside this one); an input that already has
a job — the other home sensor, so a swapped pair, or a travel limit — is refused and nothing
changes.

### Tested offline, not on the machine

`scripts/test_homing_sim.ps1` runs the server's own handler against a simulated `ZMC` with end
stops at both ends: start mid-travel, at the far end, on one sensor, on both, a light-ON
sensor, a controller whose mode 4 searches the other way (stopped after 3.2 mm, no end stop
hit), a Y2 that follows redefinitions (refused before any motion), STOP mid-search, and the
sensor check wired right, swapped, on an unexpected input, and light-ON. `scripts/test_stop_during_homing.ps1` checks
STOP over real HTTP while a homing cycle holds the server. ⚠ The simulator is built from the
same reading of the ZMotion documentation as the server; it proves the server does what it
intends, not that the controller agrees. The first home is run with a hand on the E-stop.

### Still open

- The X/Y pairing of the factory stop figures (§17.8e): after the first Reset, a tape measure
  from the stopped gantry to the rear end — 135 mm means the file's pairing is right, ~110 mm
  means it is transposed.
- `x_home_gap_mm` / `y_home_gap_mm`: the owner's measurement from each end stop to where its
  sensor fires.
- The reed limits on `IN2` / `IN3` are read by nothing; no controller-side limit exists.
- Latch homing on `IN0` / `IN1` (§17.8f) is still not written.

#### 17.8h One button, and a search this host drives instead of `DATUM()` (2026-10-18, later)

Owner, after confirming both sensors with the one-press check: *"the sensors are confirmed but
it won't arm … one button: it arms, I press reset, it goes to the right corner, the sensor
confirms the position, it goes onto home and stops."* Logged first in
`docs/SAFETY-RESIDUALS.md` (2026-10-18, second entry).

**Why it would not go.** §17.8g's probe runs at every arm and writes Y1's counters with Y2
linked. If Y2 followed (`$true`), Reset was disabled and the page — matching the general
"Reset cannot home" line first — told the operator to run the sensor check he had just passed;
if the probe could not run (`$null`), Reset refused with "disarm and arm again". Either way the
operator saw a machine that would not arm. ⚠ Which of the two happened is **not known** from
here: the line under the page would say.

**What changed.**

| step | before (§17.8g) | now |
|---|---|---|
| arm | separate ARM press, then Reset | Reset arms itself if the gantry is not live (`Invoke-Arm`, the ARM button's own sequence); the page asks once |
| search | `DATUM(4)` with `INVERT_IN`, a wrong-way guard, and counters zeroed first | `MOVE` toward the sensor at 20 mm/s, `?IN` polled with no sleep, `CANCEL` the moment it reads blocked; then `MOVE` out at 2 mm/s until it reads clear — that `DPOS` is the edge |
| datum | `DATUM()` zeroes each axis (Y1 with Y2 linked) | nothing redefined during the search; once both edges are known, `Set-Datum` names the current position from them with the Y2 link out |
| stop position | relative to the home corner | relative to where the gantry actually stands after creeping off |

✓ It relies only on `MOVE`, `?IN`, `?DPOS` and `CANCEL`, all already used on this machine,
plus the level the sensor check recorded. None of §17.8g's three inferences — mode 4's
direction, the origin input's active level, `CONNECT` and a redefinition of Y1 — is on its path.

⚠ Precision now depends on the poll: about one LAN round trip × 2 mm/s at the edge (a few µm
in the simulator), and ≈ 0.1–0.2 mm overshoot past the sensor on the fast approach, where a
sensor at the mechanical extreme leaves little room. A stalled link stalls the stop, so a
search that cannot read its input sends `RAPIDSTOP` and gives up.

⚠⚠ **The arm probe is removed** — put to the owner as a question first, since it is a safety
check, and removed on his answer (2026-10-18, 04:23 UTC). On the new path it guarded nothing:
no linked axis is redefined, and the one function that writes gantry counters
(`Set-GantryCounters`) drops the Y2 link first. ⚠ Whether `CONNECT` moves Y2 on a redefinition
of Y1 is therefore measured nowhere now; the simulator runs a controller that does, and the
gantry still homes with zero racking.

`scripts/test_homing_sim.ps1` now also runs Reset from a **disarmed** machine through the real
arm sequence, a controller that stops answering mid-search, and counts writes to Y1's counters
while Y2 is linked (zero on every path, arming included). 13 cases pass; the end position is
within 0.005 mm of where the simulated sensor puts it. ⚠ Same caveat as §17.8g: a simulator built
from this repo's reading of the controller.

#### 17.8i First Reset on the machine; faster search; the marker button (2026-10-18, 05:03 UTC)

✓ **Reset worked on the machine** after `ae4571d` cleared `MAIN.BAS`'s limit inputs: it armed,
homed both axes and stopped on the factory stop position (owner: *"it came exactly here and
stopped"*). Then he asked for two things.

**Faster.** The search ran at 20 mm/s. Speed costs nothing in precision here — the home is the
point where the input clears on the 2 mm/s creep — but it does set how far an axis slides past
the point its sensor fires, and §17.8d says that margin is unmeasured. So the search goes to
50 mm/s with the stop made sharper instead of longer: no S-curve during the search (arming sets
`SRAMP = 50`), `DECEL` 5000 mm/s², cancel before reading the position, `IDLE` read every fourth
poll. Estimated slide ≈ 0.5 mm; the simulator (1 ms per command) gives 0.40 mm on both axes.
**Every Reset now reports the slide it measured** ("past the sensor: X … mm, Y … mm", and in
Persian in the page log), so the margin question gets data instead of guesses. The move out to
the stop position runs at the jog speeds (X 500, Y 200 mm/s). Logged first in
`docs/SAFETY-RESIDUALS.md` (2026-10-18, fourth).

**"A button that stopped exactly on the marker."** The top camera's round-mark tools already
existed as a three-step setup (`calibrateTopCam`, `teachRefMark`, `visionHome`). They are now one
button, **🎯 رفتن دقیق روی نشانگر** in the motion tab: top lamp on, go to the recorded marker if
it is not in view, centre it on the image (≤ 5 mm steps, two agreeing detections each). The
first press, with the marker in view, calibrates the camera (1 mm in X and Y) and records the
marker. It **positions only** — the datum stays the sensor home — and reports the marker's
distance from where it was recorded, i.e. the sensor home's repeatability, measured. A record
more than 2 mm off is from an older reference and is taken again.

✗ **Found on the way:** `/api/datum/from-mark` called `Set-Datum` without a source, so the datum
became `corner_manual` and every move after it was refused once sensor homing was on. Fixed
(source `mark`); the new button does not call it.

⚠ **The top lamp did not light because nothing reached the head board.** Its port on the PC
(`Ethernet 2`, `192.168.2.100`) reads *Disconnected* — no cable or no power at the board — so
the nozzles and valves cannot be commanded either. The server used to report the lamp ON
regardless (unacknowledged UDP); it now checks for a live port on the board's subnet and says
which port is down. Also seen at 05:02 UTC: the ZMC and the gantry board stopped answering the
PC at all (ping timed out), and the server disarmed and cleared the datum as designed. Rotation
and Z lift (owner, 05:27) are head-board commands too, so they share that cause.

✗ **"Nozzle 5's adjustment is not saved; it goes back to its default"** (owner, 05:26). The
calibration tab's flow — go over the bottom camera, micro-jog the tip to the centre, *save* —
saved the file without ever turning the jogged position into an offset, so the next visit used
the factory offset again. Save now sets `offset = bottom camera centre − gantry` for the nozzle
last taken there (refusing if the selection changed), shows old → new before writing, and
marks it `bottom camera, centred by the operator`. Nozzle 1 with an imprint offset moves the
camera centre instead, as wizard step 2b does. The status position is now reported to 0.001 mm
(one pulse is 0.002 mm); at 0.01 mm the last 10 µm of a micro-jog were thrown away.

### 19 Both velocity ceilings, and why the gantry's gear is already right (2026-10-17)

Owner: *"three thousand revolutions is our speed ceiling"* — the motor's rated speed,
3000 rpm. ⚖ That is a motor figure, and a step/direction axis has **two** velocity
ceilings. The lower one wins:

| ceiling | arithmetic |
|---|---|
| motor | `rpm / 60 × mm per rev` |
| controller | `max pulse rate ÷ pulses per mm` |

⚠⚠ **This section first claimed the machine was locked at 100 mm/s, a tenth of the servo.
That was wrong, and it is corrected here rather than quietly rewritten.** The 100 mm/s
came from `P1-44/P1-45 = 128/10` and the 5000 pulses/mm of the **bench rail** (§16.3), and
was carried over to the machine without evidence. The owner then stated (2026-10-17) that
**all three gantry axes are set to `128/1`**, which is a different machine entirely. The
error is recorded because a reader acting on the first version would have coarsened the
gear tenfold for nothing.

#### What `128/1` actually gives

`1 280 000` internal counts per revolution divided by a gear of `128` is **10 000 command
pulses per motor revolution**. At the rated 3000 rpm — 50 rev/s — the drive therefore wants
`50 × 10 000` = **500 000 pulses/s**, and the `ZMC`'s line-driver output delivers exactly
**500 kpps** (§11.2).

✓✓ **The two ceilings coincide exactly, and — the useful part — they coincide for any
mechanical lead.** Let the lead be `L` mm/rev. The motor ceiling is `50 × L` mm/s. The
scale is `10 000 / L` pulses/mm, so the controller ceiling is `500 000 ÷ (10 000 / L)`
= `50 × L` mm/s. Identical, whatever `L` is. **So this gear can be called optimal without
knowing the machine's lead**, which is exactly the number nobody has measured.

With the 20 mm lead measured on the bench rail, both come to 1000 mm/s and the scale is
500 pulses/mm — which is what `autorun.bas` already carries, from an independent route.

#### The 17-bit trap, and why it does not apply here

⚠ A reader reaching for the motor's encoder depth at this point gets the wrong answer. The
`ECMA-C20604RS` is **incremental 17-bit**, 131 072 counts/rev (§ the `ECMA` naming table) —
and that figure plays **no part** in the gear arithmetic. The drive's own citation settles
it: *"the `ASDA-A2`'s internal encoder unit is **1 280 000 pulse/rev, fixed**, whatever the
motor's own encoder bit depth"* (MANUAL §7.6; `P1-44`/`P1-45` at p. 8-69), already recorded
above in the gear-ratio section. `P1-44/P1-45 = 1 280 000 / P`, so `128/1` gives
`P = 1 280 000 × 1 / 128` = **10 000**, and `128/10` gives 100 000 — which is exactly the
figure the bench rail's 2026-10-06 run was read against.

Substituting 131 072 instead would give 1 024 pulses/rev, about 51 kpps at rated speed and
tenfold headroom, and would make this section's conclusion wrong. It is the motor's number,
not the drive's.

⚠ This holds because these are **Delta** drives. `P1-44`/`P1-45` do not exist on a `PS100`,
so the owner setting them on three axes is itself evidence that all three gantry axes are
Delta — consistent with `CLAUDE.md`'s 2026-10-16 correction, though not a statement of it.

#### Why neither direction is an improvement

* **Coarser** (fewer pulses/mm): the controller gains headroom it cannot use, because the
  motor still stops at 3000 rpm. No speed, less resolution.
* **Finer** (more pulses/mm): the pulse rate becomes the limit and the axis falls behind
  the servo — the bench rail's state.

So `P1-44/P1-45` is **not** a parameter to change on this machine. Modelled in
`smt_planner::limits::AxisDrive`, which reports which ceiling binds and what a change
would cost.

⚠ **Which drive sits on X, Y1 and Y2 is worth confirming.** `CLAUDE.md`'s latest dated
correction (2026-10-16) says the Delta `ASD-A2-0421-L` units are fitted and `ZMC`-driven;
earlier entries describe `PS100` units. The owner setting `P1-44`/`P1-45` on three axes is
a Delta parameter on three axes, which supports the 2026-10-16 reading, but it has not been
stated outright.

⚠ **Velocity is not the number that decides cycle time.** Acceleration is, on the move
lengths this machine makes: reaching 1000 mm/s within a 50 mm hop needs about 10 m/s², and
below that the axis never reaches its top speed at all, so the ceiling is not what is
costing time. `AxisDrive` therefore offers **no** conversion into `MotionLimits` — the
planner's limits stay non-authoritative until the acceleration is measured on the machine.

### 20 Should the 80 feeders move to the `ZMC`? Not yet, and not alone (2026-10-17)

Owner's question: the feeders hang off the vendor `STM32` gantry board — should the `ZMC`
take all 80 over?

**It is possible.** The controller has **12 general outputs** on board (plus one per axis),
which is nowhere near 80 — but its manual's feature list offers CAN expansion to **512
isolated inputs or outputs** over `ZCAN` with `ZIO` modules (§1.3, §1.4 table, ch. 3). At
16 outputs a module that is five to seven modules, their power, their panel space and 80
re-landed feeder wires.

**Three reasons to say not yet.**

1. ⚠⚠ **It removes no controller.** The vendor gantry board also owns the conveyor and its
   clamp, the vacuum pump and the rail width (§12). Move only the feeders and the board is
   still there, still on its own link — so the stop still has to reach three controllers
   over three links, which is the gap `CLAUDE.md` names. The consolidation argument only
   pays if *everything* on that board moves, and that is a much larger job than 80 wires.
2. ✓ **The speed gain people expect from this is already available in software.** A feeder
   advance is `01<n>k` / `01<n>q` to `:1000`, and the vendor boards **never acknowledge
   anything**. So the host can fire the next feeder's advance and travel to the board in
   the same breath; nothing about the present wiring forces the wait. If the current code
   waits, that is a host-side sequencing choice, not a hardware limit.
3. ⚠ **It is the kind of rewiring that is expensive to get wrong.** 80 circuits, no label
   convention recorded, on a machine that currently advances feeders correctly.

**What moving them would actually buy**, and it is worth revisiting for: *deterministic*
timing. On the `ZMC` a feeder output can be fired from the motion program at a position,
rather than by the host guessing across a `UDP` link with no acknowledgement. That is a
real gain for a machine running near its limits, and no gain at all for one that has not
yet placed a part.

⚠ Unchecked if it is ever done: what a feeder solenoid draws against the `ZMC`'s **300 mA**
per output (§1.3), and whether the feeder coil is 24 V. Neither is in this repository.

**Recorded position:** keep the feeders on the vendor board. Revisit when a measurement
shows the feeder path is costing cycle time, or as one part of retiring that board whole.

---

## §21 The feeder stroke is host-side time, and it was being paid twice (2026-10-17)

Follows §20, which recorded why the 80 feeders stay on the vendor board. The owner's
question there was about throughput, and §20's second answer — *the expected speed gain is
already available in software* — is now built.

### Where the time was going

The pneumatic stroke (`docs/udp-protocol.md` §10.21) is three datagrams with the feeder
row's own `间隔时间` between them:

```text
"01" + <feeder> + "k"   →  :1000      solenoid off
Sleep(间隔时间)
"01" + <feeder> + "q"   →  :1000      solenoid on
Sleep(间隔时间)
"01" + <feeder> + "k"   →  :1000      solenoid off
```

**Those sleeps belong to the host, not to the board.** The gantry board is `UDP` and
acknowledges nothing, so no part of the link requires the host to be idle across them. A
host that waits pays the stroke twice: once in the feeder, and once in a gantry that could
have been travelling. Over several hundred placements it is the largest single piece of
avoidable host-side time this project has identified.

⚠⚠ It was also costing something that is not throughput: `webui-server.ps1` ran those
sleeps on the thread that owns `$listener.GetContext()`, so **`/api/stop` could not be
served while a feeder advanced**. Logged in `docs/SAFETY-RESIDUALS.md` (2026-10-17, second
entry), before this section, per the standing rule.

### The scheduling result

`smt_planner::overlap` places each stroke as **late as it can start and still be finished
on arrival**: `start = max(arrival − stroke, the moment the nozzle last lifted clear of
that feeder)`. Three outcomes follow, and they are the useful part:

| case | outcome | what it means |
|---|---|---|
| the approach move is longer than the stroke | `Hidden { slack_s }` | the stroke costs the run **nothing** |
| the window is shorter | `Delays { wait_s }` | the machine still waits, and by exactly this much |
| two picks from the **same** feeder in quick succession | the window opens only at the lift | the second stroke is clamped, never shortened |

`OverlapPlan::still_waiting()` ranks the feeders that still cost time, worst first. That
list is the actionable output: a feeder near the top either has an interval longer than it
needs, or sits too close in the route to the placement before it. Nothing is averaged away.

### The rule that makes overlapping safe

A feeder may be stroked at any time **except while a nozzle is inside it**. The clamp is per
feeder, which is the granularity the hazard has — a tape moves only inside its own feeder,
so a stroke on feeder 12 is unconstrained by a nozzle down in feeder 13.
`OverlapPlan::violations()` re-checks the finished schedule against both bounds instead of
trusting the construction, and a test asserts it is empty for every case in the module.

⚠ The seconds are computed under `MotionLimits`, which is still the placeholder set, so
`CostBasis` travels with every plan and says the figures **rank** schedules and are not a
cycle time. The axes' acceleration ceilings measured on the machine are what turn them into
real seconds — the same measurement §19 and the planner already wait on.

⚠ Unmeasured and carried rather than guessed: how long the tape needs to settle *after* the
last datagram. `FeederAdvance::settle_s` defaults to zero, which is the vendor's own
assumption inherited, not a figure established here.

## §22 The datum has a provenance, and one press after power-on (2026-10-17)

§17 established *why* the controller does not know where the gantry is at power-on: the
`ECMA-C20604RS` encoders are incremental, the `ZMC` keeps its position in volatile count,
and `autorun.bas` has no home cycle. What it left behind was a workaround — the operator
ticked a box saying the gantry had been pushed to the rear-right corner, and the server took
that as the origin.

The home switches are now confirmed on the machine (team note *gantry-home-sensors*: two
`EE-SX672-WR`, `NPN`, at the right extreme; the upper homes X, the lower homes Y; a
`MS-324/988` reed switch at the beam's left end is an X travel limit, **not** a home). So the
workaround can retire. This section records what replaced it and, more usefully, **what the
machine had to prove before it was allowed to**.

### 22.1 Three ways to know where the gantry is, and they are not interchangeable

A datum now carries `datum_source`:

| source | how it was obtained | worth |
|---|---|---|
| `switch_home` | the axis drove onto its own switch and the controller reported the edge | repeatable to the switch's own repeatability |
| `mark` | the top camera found a taught mark | only valid if the gantry was parked on it and nobody pushed it |
| `corner_manual` | a person pushed the gantry to a mechanical end and said so | repeatable only as far as the end stops, over an **unmeasured** X stroke |

Before this, all three produced the same fact — "the datum is set" — and every gate in the
server treated them alike. ⚠⚠ `Test-GantryReady` now **refuses** to move from a
`corner_manual` datum once switch homing is available, and names the press that fixes it.
A silent fallback to the worse reference is how an operator comes to believe the machine
homed itself when it did not.

### 22.2 The input check: why a sensor proves itself on the wire

Homing is not switched on by a setting anyone can type into `machine-state.json`.
`/api/io/datum-check` reads every input as a baseline, the operator triggers that one sensor
by hand on the machine, and the server reads again. Confirmation is granted **only if exactly
one input changed and it is the input named for that axis**. Two inputs changing proves
nothing and is refused; the wrong input changing reports which input the sensor is actually
on, which is the more useful answer anyway. Both axes confirmed, the server writes
`homing.method = "switch"` itself.

The reason is the hazard and not tidiness. ⚠⚠ **A homing search on this machine is an
unbounded move.** `P2-15 = P2-16 = P2-17 = 0` on the Delta drives (§9.4) and the `ZMC`'s
inputs define no limit, so the only bound on the search is the travel-and-time limit in
`Invoke-AxisDatum` — software, in the same host that would be at fault for the wrong input
number. A figure typed into a config file is not evidence for an unbounded move. A figure the
controller was **seen** to change is. The whole check is read-only: `/api/io/inputs` and two
samples of it.

### 22.3 What is deliberately not automatic

⚠ **The homing cycle does not start by itself at boot**, and this is a decision, not an
omission. An unbounded move with nobody at the machine is the one thing this project must not
ship. What the software does instead is make the press *required* — a banner above every tab
states what the machine knows about its own position and stays up until a datum exists, and
the move gates refuse without one — and *sufficient*: one `/api/datum/reset` homes both axes
or refuses, and never falls back.

### 22.4 Residuals this does not retire

- ⚠⚠ Homing moves Y1 and Y2 together on **one** switch. It homes the gantry; it does not
  square it, and **racking stays undetected** — no sensor on the left Y side, and nothing
  compares the two counts (§3).
- ⚠ No second sensor at either opposite end, so neither axis has a hardware-enforced travel
  limit, homed or not. The `MS-324/988` is one end of one axis and is read as a limit input,
  not as a home.
- ⚠ `500 pulses/mm` is still unverified with a ruler on this machine (§19), so a homed
  position is an exact count in an unverified unit.
- ⚠ `x_at_home_mm` and `y_at_home_mm` are still `0.0`. The owner's measurement — the distance
  from each mechanical end to where that sensor first fires, **labelled by axis** — is what
  fills them; a swap is about 22 mm.
- ⚠ The `DATUM()` mode numbers are unverified on this unit.

Logged in `docs/SAFETY-RESIDUALS.md` (2026-10-17, third entry) first, per `CLAUDE.md`.

---

## ⚠⚠ §23 The head controller is a clone PLC (decided 2026-11-01, not fitted)

**DECIDED, NOT FITTED, NOT POWERED.** Nothing in this section moves or powers anything. Every
physical step is for the owner, at a bench, with the new board alone. The working document is
[HEAD-PLC.md](HEAD-PLC.md); this section is the evidence record behind it.

Tags used here, besides the three at the top of this file: **SELLER** (marketing text, not a
measurement), **SEEN** (visible in the owner's photo, a phone screenshot of about 6 px/mm with
no IC marking legible), **DOC** (a primary document that was opened), **PRECEDENT** (another
clone family, **not this board**), **GUESS**, **UNKNOWN**.

### 23.1 What happened and what was decided

- REPORTED (owner): the vendor head board (`192.168.2.116:2000`: the twelve Z lifts, twelve rotations and 24 valve
  outputs of the controller table, `CLAUDE.md:199`) died on **2026-10-29**. Cause unknown; the
  only change reported before it was the swap to new SAMSR rotation motors
  (`/mnt/project-files/head-board-burn/head-board-burn-fa.md`, hypothesis 1: the only reported change).
  Its firmware was never backed up (`CLAUDE.md:252`: it could not be read out over SWD).
- REPORTED (owner): what the head carries now: **8 vacuum valve coils** (H103-DM, 24 V; the label reads H103-DM,
  `CLAUDE.md` writes H1O3-DM), **8 Z steppers, 8 R steppers**, and the Z home sensors. The
  machine is populated with 8 of 12 head positions (`docs/HARDWARE-FINDINGS.md:195`). The old
  board had 12 home inputs (`docs/HARDWARE-FINDINGS.md:33`), 9 wired, and only suction valves
  1 to 8 wired (burn report, photo of the front only, outside this repo:
  `/mnt/project-files/head-board-burn/head-board-burn-fa.md`).
- REPORTED (owner): on **2026-11-01** the owner bought a Mitsubishi-imitation PLC, listed as
  `F3U48-30-16H-4AD-2DA-2T-USB-Ethernet` ("仿三菱16轴PLC", 44 in, 28 out, Ethernet, GX Works2),
  and decided it is the head controller. **It is not fitted and not powered.** He asked for its
  program to be written too, so the project is not stalled.
- A five-agent research run, three adversarial verifications and a critic produced the verdict
  recorded in `HEAD-PLC.md` section 1: **bench evaluation of the board alone: proceed. Fit to
  the head: NO-GO** until gates G0 to G8 pass, and NO-GO outright if the seller cannot supply a
  manual that names the pulse instructions and the header pinout.

### 23.2 What each statement rests on

There is **no primary document about this board** in anything reachable: no manual, no maker
name, no pulse-header pinout, no instruction list. The first three blocks below are about this
board's listing, this board's photo, and one opened page about the real Mitsubishi family. The fourth is precedent, plus the one
Mitsubishi Ethernet statement that was read only through a summarising tool.

**Block 1: seller or maker text only (marketing, not measurement)**

| Statement | Tag |
|---|---|
| Listing: 16 axes, 44 in, 28 out, Ethernet, GX Works2, new, "仿三菱" (imitation of Mitsubishi) | SELLER |
| Board silk: "16AXIS 400K", "Interpolation control", "RS485/CAN/Ethernet BUS", "USB download" | SELLER (maker marketing text; silk is not a specification) |
| Sibling listing, a **different model** (F3U48-32-16H-4AD-2DA, lollette.com): 16 axes "up to 300 kHz", pulse "5V differential (pulse + direction)", outputs "NPN", 24 V | SELLER, other model |
| Same listing: "Up to 5A" is a spec-table total, not a per-point rating | SELLER, other model |
| Same listing claims program download over USB, Ethernet or serial and "HMI and MES connection", but lists only Modbus ASCII/RTU. It names no Ethernet protocol, links no manual, does not mention interpolation, and says "compatible alternatives, not original OEM products" | SELLER, other model |

**Block 2: seen in the owner's photo (screenshot resolution)**

| Statement | Tag |
|---|---|
| 16 headers silk "DIR+PUL", about 4 pins each. Pin names are not legible; the pin count is a guess | SEEN, pin count GUESS |
| Input labels X0..X57 and Y40..Y75, in octal | SEEN |
| `OUT1` G0 + Y40-Y47; `OUT2` Y50-Y57 + G1; `OUT3` Y60-Y67 (no labelled common); `OUT4` Y70-Y75 + 0V; `24V 24V` beside POWER | SEEN |
| RUN/STOP slide switch, USB-A receptacle, RJ45, round mini-DIN, fitted red AD INPUT connector | SEEN |
| Coin-cell footprint empty. "DA OUT" and "G0 T+2 T+1" are bare holes. The "2T" legend was not found | SEEN |
| No safety marking or component is legible. That is absence at screenshot resolution, **not proof of absence** | SEEN |
| Capacitors: three read about 6.3 V, one probably 35 V, four (two blue-top, two large black) not legible | SEEN, partly legible |
| No fuse or TVS identified. Three unmarked SMA/SMB-size parts and an empty 2-pad footprint beside POWER cannot be excluded. Two buck-style stages and no transformer are visible, so logic is probably not isolated from 24 V | SEEN (absence), isolation INFERRED |

**Block 3: a primary document opened (the real Mitsubishi family, not this board)**

| Statement | Tag |
|---|---|
| Real FX3U/FX3UC main unit: 3 independent axes at 100 kHz. FX3U-2HSY-ADP: 2 axes at 200 kHz, max 2 units (FX3U only). FX3U-1PG: 1 axis at 200 kHz, max 8 units on FX3U and 6 on FX3UC. Interpolation appears only in the page intro, as dedicated positioning modules | DOC: https://www.mitsubishielectric.com/fa/products/cnt/plc_fx/pmerit/contents/positioning/index.html |
| So "16 axes" and "interpolation control" are maker extensions with no Mitsubishi specification behind them | INFERRED from the DOC row |

**Block 4: precedent, and one document read only through a summarising tool**

| Statement | Tag |
|---|---|
| Real FX3U Ethernet modules speak a subset of the A-compatible 1E frame with a 32-word limit per command. 3E/SLMP belongs to Q/L/iQ families and the SLMP manual does not list FX3U | DOC, extracted by a summarising fetch tool and not re-read against the PDF: FX3U-ENET manual JY997D18101 section 3.5 and Mitsubishi FAQ 24702 (ENET-L). Treat as PRECEDENT until checked. The 1E **byte layout** is reconstructed from text fragments and is UNVERIFIED (`HEAD-PLC.md` section 4) |
| Readback registers differ (D8340 is absent in one family). Some instructions are unsupported. One family is NPN-input only | PRECEDENT (Lingyi FX-32 V6.6 manual) |
| One family has an aggregate pulse cap: 100 kHz per axis but 250 kHz total. Its manual contradicts itself (200 kHz elsewhere, that figure including high-speed pulse input) | PRECEDENT (same manual, sections 7 and 17) |
| Ethernet is typically Modbus TCP on port 502 (2 or 4 connections) and/or MC on 5551 and 6551 (one connection per port in one manual), default IP 192.168.1.18 | PRECEDENT |
| MrPLC admin, 2024-04-19: "For real production i would not use a clone !!!!!" | PRECEDENT, opinion: https://mrplc.com/forums/topic/44097-wrong-values-on-fx3u/ |
| A hackaday teardown of another small clone found documentation "non-existent" (compatibility listings, not the board's own manual) and a read-protected STM32F103 | PRECEDENT: https://www.hackaday.io/project/187114-repurposing-a-plc-clone-for-use-with-arduino |
| No reports exist for this board. Absence of reports is not evidence of quality | UNKNOWN |

Added 2026-11-02: one third-party open firmware tree (Chuanrenji FX3U-IE V8.8) was read as a
reference. Its image and pin map are REFUTED as this board's (§24.2), and whether the clone is
a derivative of that code is UNKNOWN, leaning no. It adds no row to Blocks 1 to 4 and changes
none; everything it says is V8.8 only and is kept in §24, not here.

### 23.3 What is unknown

**UNKNOWN for this board: everything else.** In particular: the maker, the MCU and Ethernet
chip, the firmware version; the pulse engine (concurrent axes with independent ramps, exact
pulse counts, behaviour at stop, aggregate frequency cap, "400K" per axis or in total); which
Y points carry PUL and DIR; the pulse-header pinout and level; the Ethernet protocol, ports,
default IP, connection count and authentication; the output state at STOP, power-up, CPU or
watchdog fault and Ethernet loss; scan time; retention (the battery footprint is empty); input
type and voltage; output type, per-point and per-group rating, clamp diodes and short-circuit
protection; supply range, isolation and what the `24V` terminals beside POWER are; the PLC type
to select in GX Works2 and the role of the USB-A port; the real price and return terms.

**Update 2026-11-02, see §25.** The maker's manual, a factory board diagram and seller chat
answers arrived later the same day. They are DOC and CHAT evidence, not a measurement. They
narrow part of this list (the channel scheme, the register layout, the stated rates, the
Ethernet defaults, the input and output electrical facts) and leave the rest open; the list that
is still open is §25.11. This paragraph is the state of knowledge before that, kept as written.

### 23.4 44 inputs or 48, 28 outputs or 30

| | Seller text | Silk (octal) | Arithmetic |
|---|---|---|---|
| Inputs | 44 | X0..X57 | 57 octal is 47 decimal, so **48** points |
| Outputs | 28 | Y40..Y75 | 40 octal is 32 and 75 octal is 61, so **30** points |
| Reading that gives the seller's numbers | | X0..X53 and Y40..Y73 | 53 octal is 43 (44 points), 73 octal is 59 (28 points) |

- The reading in the last row is **INFERRED**. No document says it.
- INFERRED (weak, naming pattern only, from a different model, so this is a pattern and not evidence): the model string reads 48 and 30,
  as the silk does, and the sibling's URL slug (`48di-32do`) reads the same way for its `-32-` model.
- Neither pair changes the fit: the head needs 8 inputs and at most 25 outputs (8 vacuum, one
  lamp, optional enable lines). That budget assumes the 16 PUL and 16 DIR points are separate
  from Y40..Y75, which is UNKNOWN (seller question 5 asks, with Y0-Y37 as a guess).
- What the discrepancy does show is that the seller's numbers are not a specification. The
  usable count is whatever the bench proves (test T1 and the seller's answer to question 8).

### 23.5 Wiring cautions (nothing below is verified for this board)

**Do not wire by cable colour.** Full text in `HEAD-PLC.md` section 3.

- ⚠ **Pulse header level and pinout are UNKNOWN** (not legible; the only statement is the
  sibling's "5V differential", marketing for a different model). If the four pins are
  PUL+/PUL-/DIR+/DIR-, pin-to-0V readings are meaningless: measure between candidate pairs.
- ⚠⚠ **Never put 24 V on a header pin.** No series-resistor value is given until the old
  driver model and its input stage are identified: the Leadshine DM542E wants 1 kohm at 12 V and
  2 kohm at 24 V, while the DM556 ships set for 24 V with selector S2 and needs no 2 kohm, so a
  fixed rule can underdrive one driver or fail to protect another. The old board's flat cable
  (FC-30P) carried Z1-Z12 signals next to 5V/GND/24V, and a drive-path fault pushing 24 V back
  into the logic is the burn report's leading hypothesis (hypothesis only, photo of the front).
- ⚠ **5 V budget:** if a header 5 V pin feeds driver optocouplers, 32 inputs at 7-16 mA is
  224-512 mA from a rail of unknown rating.
- ⚠ **Sink or source is unproven.** Outputs are probably NPN sink (weak inference; the sibling
  says NPN). Inputs depend on the S/S wiring, which is unknown; one unlabelled terminal at the
  left of block 1 is probably the common (GUESS). Prove outputs with a diode test and a
  resistor load before any coil.
- ⚠ **Capacitor ratings.** Any capacitor on the new board's 24 V path must read 35 V or more
  before first power. STOP if any reads 25 V: the burned board had five 100 uF 25 V capacitors
  on a 24 V rail. Four capacitors here are not legible.
- ⚠ **Flyback diodes.** Fit one at every coil (1N4007-class, cathode to the + side) and assume
  the outputs have no clamp. Fuse each group of at most 4. The old board's ULN2003-class clamp
  diodes only work if the COM pin is tied to the coil supply, which was never checked (chip
  identity unconfirmed: report says probably ULN2003A, `docs/HARDWARE-FINDINGS.md:34` says
  ULN2803-class). If the clamp was absent, valve kick on the shared rail is a burn candidate
  (GUESS). A plain diode lengthens valve release (GUESS): time it.
- ⚠ **Group commons.** G0 is on OUT1 and G1 on OUT2; OUT3 has no labelled common; OUT4 carries
  0V and 24V next to the board's own power. G0/G1 are not Mitsubishi COM terminals. Establish
  by continuity which common each group returns to.
- **Hold or drop is the owner's decision and is not yet made** (section 23.6).

### 23.6 Output state at STOP is a decision first, a measurement second

- **UNKNOWN** for this board: every output at RUN to STOP, power-up, CPU or watchdog fault and
  Ethernet loss.
- The repo's stop policy is that a stop does not drop a held part
  (`webui-server.ps1:8444-8451`), and the E-stop cuts motor power, not pneumatics
  (`docs/SAFETY-RESIDUALS.md:139-140`).
- On a sink output with energise-to-disable drivers, **"all off" means enabled and holding**,
  while all valves de-energised means **every held part drops** (3/2 NC valve: de-energised
  vents, INFERRED, no datasheet). "All off" is therefore **not** automatically the target.
- The owner decides hold-or-drop, and for how long. Then the per-line target state is written
  from that decision and each driver's enable polarity (gate G3), and only then are the output
  states measured against it.

### 23.7 The E-stop arrangement: one option for the owner, not a design

⚠⚠ **This is not the stop design and not a safety function.** It needs a qualified electrical
review and a docs-first entry before anyone wires it.

- Baseline option: the existing E-stop contact in series with the coil of a contactor `K2` that
  cuts the driver supply. No PLC output in that path. The PLC logic feed is not cut. An
  auxiliary contact is read by a PLC input. Use contacts rated for DC inductive switching and
  allow for driver bulk-capacitor inrush on re-close.
- A contactor `K1` on the valve supply is a **separate owner decision**. It reverses the
  recorded property that the E-stop does not cut pneumatics and a held part stays held. It
  would drop parts on every E-stop.
- Cutting driver power drops holding torque. If Z is back-drivable it falls. That is measured by
  hand first (gate G0).
- This rewires the machine's only protective device. A contactor can weld unmonitored, and the
  auxiliary-contact read is software.
- **What the E-stop removes on the head today is unrecorded** (driver supply, valve supply,
  pump, a held part). A hand on the E-stop does not by itself protect the head until that is
  measured.

### 23.8 Clone and counterfeit risk

- The listing itself says "仿三菱": an openly unlicensed imitation with no manufacturer support
  path. The maker is unnamed.
- Whether the MCU is the part it claims cannot be judged from the photo (GUESS, no evidence
  either way). Firmware is probably read-protected and cannot be backed up (precedent only).
- Many footprints are unpopulated (battery, T and DA terminals, protection area). Whether that
  is intentional is unknown.
- **Opaque firmware again.** The owner rejected the factory board because its firmware was
  opaque and buggy; this clone is equally opaque.
- Back up the GX Works2 project and parameters, record the firmware version, and buy a second
  unit only after the first passes bench acceptance. Seller-supplied software or drivers are
  unvetted and go on an isolated laptop, never on the machine PC.

### 23.9 A recorded wish this board does NOT meet

The owner's wish of 2026-10-29 (`/mnt/project-files/head-board-burn/head-controller-selection-fa.md`, line 7) was 4-wire motors screwed under the controller's terminals,
with the drivers built in. This PLC emits PUL/DIR only. **Sixteen external drivers, their
supplies and their cables are still needed**, plus 16 PUL/DIR cable sets and the valve and
sensor wiring, through the drag chain or with the PLC mounted on the head. Where the old
drivers sit physically has been open since 2026-10-29.

### 23.10 Residuals: restated, not softened, and what is new

Standing, from `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`):
single-channel safety wiring (the E-stop needs a person), no external device monitoring, no
guard interlock, no controller-side travel limit. `UnverifiedRotationFeedback` is also active
(`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315`), and it
concerns the R axes whose motors were just swapped. Still standing: Y1/Y2 racking undetected;
the vendor boards acknowledge nothing; Z height is a belief.

New, open, and **not retired by anything in this section**:

- ⚠⚠ The head leg of a stop (`106r`, blow-close frames) goes to a dead board and **reaches
  nothing today**. Head commands are refused by the arm gate, the stop gate, a head restart (`head_rebooted`) and the head gate;
  the head gate (this PC's head-subnet port up, then an ICMP ping answered) is the only test that a head board exists.
  Stops are never refused.
- ⚠⚠ The E-stop is the only stop known to remove gantry motor power. Its effect on the head's
  driver supply, valve supply, pump and a held part is **unrecorded**.
- ⚠ Output state at STOP, power-up, fault and Ethernet loss is unknown.
- ⚠ The cause of the 2026-10-29 loss is unknown, so a new board on the same chain can die the
  same way.
- ⚠ The PLC is an **uncertified device with opaque firmware and unknown retention**. Its
  Ethernet writes are unauthenticated in every candidate protocol.
- ⚠ A stop must now reach three controllers (the ZMC, the gantry board, the head PLC), and only
  the E-stop reaches all of them. The arm gate and admission check are per command, not per
  link (`docs/HARDWARE-FINDINGS.md:2520`, §12); nothing models "accepted by two of three". Still open.
- **No safety function is claimed.** The ack, heartbeat and watchdog ladder is an interlock
  inside an uncertified device; it depends on the ladder, the scan, the pulse engine and the
  outputs all working.

### 23.11 Repo evidence cited (each line verified in the worktree on 2026-11-01)

| Citation | What it shows |
|---|---|
| `CLAUDE.md:199` | the head board row of the controller table (`192.168.2.116:2000`) |
| `CLAUDE.md:252` | the head board's firmware could not be read out over SWD |
| `CLAUDE.md:284` and `CLAUDE.md:293` | the rule "do not propose ... replacing the controllers", and the 2026-11-01 note under it saying that for the head this is now the owner's own decision |
| `CLAUDE.md:407` | the Z lift scale, 100 pulses/mm, "read from the configuration file and checked by nothing" (stale on this point, next row) |
| `docs/SAFETY-RESIDUALS.md:1766` | Z scale confirmed on the old head chain, 1000 steps = 10 mm (2026-10-18); unmeasured on any PLC chain |
| `docs/SAFETY-RESIDUALS.md:3568` | the 17.778 R steps per degree is carried over, not measured on this machine (and the R motors were swapped) |
| `docs/SAFETY-RESIDUALS.md:4730`, `:4738` | the blow cannot be reached (`blow_polarity_unproven`); whether the E-stop cuts the pump is not recorded |
| `docs/HARDWARE-FINDINGS.md:33` | the old head's 12 home inputs plus 5V/GND |
| `docs/HARDWARE-FINDINGS.md:195` | the machine is an 8-head machine, from `xzsj.txt` |
| `docs/SAFETY-RESIDUALS.md:139-140` | the E-stop cuts motor power, not pneumatics; a held part stays held |
| `webui-server.ps1:8444-8451` | a stop does not drop a held part; head-leg effect of `106r` unproven |
| `docs/CYCLE.md:1041` | the cycle works one nozzle at a time; burst pick deferred |
| `smt-contract/src/safety_state.rs:156-161`, `:315` | the as-built residual list; rotation feedback |

The 12 `Send-Head-Udp` call sites, the stop door and the ICMP gate are cited in
`HEAD-PLC.md` section 4.

⚠ **Not done by this section** (the last step of the standing order): the `MigrationGap` rows
(Z and R scale, home polarity and type, valve polarity, stop behaviour, speed and acceleration
units, axis assignment, pulse level) are not yet written. `CLAUDE.md` carries a 2026-11-01 note
under its controller table; the head row itself stays, as a record of what the board was.

Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-01, heading at line 5010) first, per `CLAUDE.md`,
where the head leg of a stop, the E-stop's unrecorded reach and the gate list G0 to G8 are
recorded with their own line numbers. Working document, with
the gates, the wiring, the software link, the bench tests and the seller questions:
[`docs/HEAD-PLC.md`](HEAD-PLC.md).

---

## ⚠⚠ §24 A third-party open firmware tree was found (Chuanrenji FX3U-IE V8.8, 2026-11-02): a read-only reference; its image and pin map are REFUTED as this board's firmware, and whether the clone derives from that family is UNKNOWN

**READ ONLY. NOTHING FITTED, POWERED, FLASHED, BUILT OR SENT.** Nothing in this section changes
what the board is, what it does, or any gate; the head PLC stays **NO-GO for fitting until G0 to
G8 pass**. Every statement about the package is **V8.8 only**: it describes those files and says
nothing about the PLC hamed bought until the seller or a bench test says so. Logged first in
`docs/SAFETY-RESIDUALS.md` (2026-11-02, heading at line 5100), per `CLAUDE.md`. Working
document: [HEAD-PLC.md](HEAD-PLC.md) (section 4.1 rows, 4.3 rules, section 8 questions 16 to 26,
section 9.3 note).

**Update 2026-11-02, see §25.** The maker's own manual for this board family arrived later the
same day. Where a V8.8 row below disagrees with a DOC or CHAT row in §25 (default IP, port,
holding-address base, the retained D range, how Ethernet is enabled, the programming path), the
§25 row is the working assumption for this unit, untested, and the V8.8 row stays here as a
record of a different lineage. §25.12 states how the two relate. Nothing below was edited.

Tags used here, besides those of §23: **SOURCE** (a vendor source file and line, re-opened in this
session in a scratch copy of the package; nothing from the package is in this repository),
**DOC** (a PDF in the same package, text-extracted), **INFERRED**, **UNKNOWN**. Every file and
line below is relative to the package's firmware folder (`FX3U-IE-V8.8/`) and is **cited and
paraphrased, never copied**. Nothing was run, so "INFERRED" means read from lines, not observed.
No probability is attached to any verdict.

### 24.1 What the package is, and what is not known about where it came from

- It is a zip that hamed found, held in a third-party mirror; the mirror's own README and
  LICENSE sit in a sibling folder of the firmware tree. **Who put it there, and under what right,
  is UNKNOWN.** The mirror's README names no licence (it only calls the code open source), and
  its LICENSE is an unfilled MIT template with no holder or year; that the template was added by
  the mirror's owner and not by the firmware's author is INFERRED. The source headers carry the
  maker's authorship and rights-reserved lines (`users/main.c:5-6`, `users/EXTI.C:5-7`), so the
  effective licence is **UNKNOWN**. This is not legal advice. The safe reading is a **read-only
  reference**: no source, README text, table, `.gxw` content or binary from it is copied into this
  repository, and the build logs contain a Keil licence string that is deliberately not reproduced.
- The maker is named in the package's own documents as Hangzhou Chuanrenji (DOC). Two different
  shop identifiers appear, one in a source header (`users/main.c:5-6`) and one in a document
  (DOC). A paid option to lock reading of the ladder is mentioned in a source comment
  (`users/main.c:17`). The shipped images are for an STM32F103VE; the `Output/` images for V8.8
  and V8.10 are byte-identical (compared by hash in this session), and two older V4.0.x images in
  `Listing/` are a different build.
- The build log names a Keil MDK 5.14 / ARMCC 5.05 toolchain and a project path inside a
  download folder, which points to a **rebuild by a third party** (INFERRED), not necessarily
  the maker's own build. The images agree with the source tree in structure (map entries,
  vectors, the special-register table), which is a structural match and **not a byte-for-byte
  rebuild** (INFERRED).
- No hidden copy-lock, time bomb, UID check or network call was found. That is a static
  reading and **can miss things**; the only protection seen is a lock on reading the ladder over
  the serial protocol (INFERRED). `FlyMcu.rar` in the package was **not opened**.
- The package also holds GX Works2 project files, Modbus documents, a schematic (PCB V3.1, a
  21-input, 21-output board) and component datasheets. None of them was opened in GX Works2 or
  run.

### 24.2 Two verdicts, with the evidence

| Question | Verdict | Standing |
|---|---|---|
| Is the V8.8 image, or its pin map, for the PLC hamed bought? | **REFUTED** | SOURCE and DOC, V8.8 only. Do not flash it, and do not drive the board by its pin map |
| Is the bought clone a derivative of the Chuanrenji firmware family? | **UNKNOWN, leaning no** | no number is attached; it is decided by the chip marking, the seller's written answer to question 16, or family-specific behaviour on the bench (§24.4) |

**Evidence for the first verdict** (each row is a reason the V8.8 image and pin map cannot be
this board's):

| Statement | Tag |
|---|---|
| The project targets an STM32F103VE (a 100-pin part). The schematic PDF names a VCT6 part where the project file says VE; both are 100-pin F103 parts, and the difference does not change anything below. The source headers claim testing on an F103RDT6 and a VET6 | SOURCE `MDK/传人记_FX3U_PRO.uvproj:15`, `users/main.c:3`, `users/EXTI.C:3`; DOC (schematic page 1) |
| Inputs: only X0 to X24 are filtered (the rest are commented out). Outputs: only Y0 to Y17 reach pins (Y20 to Y37 are commented out). The owner's photo reads X0..X57 and Y40..Y75 (§23.2 Block 2) | SOURCE `users/PLC_IO.C:222-265`, `:269-311`; SEEN |
| Pulse output is compiled out in the shipped configuration (`PWM_OUTPUT_FUNC` is 0; the whole of `pwm_output.c` sits inside that guard; the V8.8 link map lists `pwm_output.o` as an empty entry, and the TIM1 and TIM8 update vectors resolve to the startup default handler) | SOURCE `users/PLC_CONF.H:18`, `users/pwm_output.c:14` and `:912`, `Listing/21I21OE-5AD2DA_V8.8.191216.map:3095`, `:4236`, `:4243` |
| Even with that switch on there are **two** pulse channels (`gPulse_Pro[2]`; Y0 on PC9, Y1 on PA8). The listing says 16 axes | SOURCE `users/pwm_output.h:63`, `users/pwm_output.c:50-83`; SELLER for the 16 |
| The interpreter's dispatch has no PLSR, PLSV, DRVI, DRVA, ZRN or DPLSY. PLSY exists and is itself inside the `PWM_OUTPUT_FUNC` guard | SOURCE `users/ladder.c:5942-6171` (PLSY at `:6051`, guard at `:4112`) |
| The maker names its boards like `21I21OE-5AD2DA`; the listing's name is `F3U48-30-16H-4AD-2DA-2T-USB-Ethernet`. No USB code was found in the package; its serial programming port is a USART, and the role of the listing's USB-A, mini-DIN and "2T" is UNKNOWN | SOURCE (build and schematic file names); SELLER (listing) |
| Pin budget: 48 inputs, 30 outputs and 32 pulse and direction signals add to about 110 lines, against about 112 GPIO on a 144-pin F103, which would leave nothing for serial, SPI, CAN, ADC and DAC. The assumption that Y0 to Y37 are the pulse and direction lines is itself INFERRED | INFERRED from general STM32 knowledge, not from the package |
| In the owner's photo the big chip measures about 24 to 26 mm tip to tip against the RJ45 (scale error about 5 to 10 percent), which excludes the 100-pin F103VE only. A 144-pin F103ZE is **not** excluded by size, and nothing is legible on the chip | INFERRED from SEEN; the printed marking decides |

**Why the second verdict is not "no".** The maker sells source and paid options and the code has
been public for years, so a derivative is possible; the claim set of the listing is simply far
larger than anything in this code. The network values (a fixed MAC with a W5500 vendor prefix,
the default IP and port, §24.3) are **weak fingerprints**: the W5500 layer still carries
development-board sample text (`Ethernet/W5500/w5500_conf.h:25`,
`Ethernet/W5500/bsp_spi_w5500.c:580`), and similar defaults exist in public W5500 examples (from
general memory, not from the package; INFERRED). Only two behaviours would be family-specific, the
layout of the `D7000` block and the malformed exception length (§24.4), and both need the board
powered and a frame sent.

**What the package is good for.** A readable reference for how one FX2N-class interpreter with
Modbus TCP on a W5500 behaves, a list of things to measure on any clone, and one testable
hypothesis (that this board behaves like the V8.8 tree). It is not firmware for this board.

### 24.3 What V8.8 does (V8.8 only; each row is a thing to ask or measure on this board)

Every row holds for that tree. None of it holds for the clone until the clone is proven to run the
same code.

**Network and programming**

| Statement (V8.8 only) | Tag |
|---|---|
| The only protocol is a Modbus TCP server on a W5500, on port **5000** (not 502). The unit id comes from `D8121` and is set to 1 at every boot. A frame for any other unit, including 0 and 255, is dropped **without a reply** | SOURCE `users/PLC_CONF.H:27`, `:160`; `users/main.c:129`; `Ethernet/Internet/tcp_demo.c:55-59` |
| Ethernet is **off** until bit 15 of `D7000` is set **and the board is power-cycled**; the block is read at boot only. Bit 14 selects a user-set IP and port; bit 0 selects TCP client instead of server, and a client dials its remote address by itself after boot | SOURCE `users/main.c:148-163`, `Ethernet/Internet/tcp_demo.h:13`; DOC (Modbus TCP manual, same bits, same power-cycle rule) |
| Defaults: IP 192.168.1.88, mask 255.255.255.0, gateway 192.168.1.1, DNS 114.114.114.114, port 5000, remote 192.168.1.99:5000, a fixed MAC. DHCP code is commented out. **192.168.1.88 lies inside the gantry subnet 192.168.1.0/24**, where 192.168.1.116 is a live controller (`HEAD-PLC.md` section 4.1 note) | SOURCE `Ethernet/W5500/w5500_conf.c:19`, `:28-40`, `:141-149` |
| Eight sockets, serviced **one per main-loop pass**, so each is served about once per eight passes; each frame is one `recv`, with no reassembly; no keep-alive is armed (the call is commented out); established sockets are closed when the cable is absent. A slot held by a client that vanished may stay taken | SOURCE `Ethernet/W5500/types.h:6`, `tcp_demo.c:115-156`, `users/main.c:159-160`, `:218-243`; the once-per-eight arithmetic and the stuck slot are INFERRED |
| Two coded delays stand on the way to listening: 2000 ms at the start of `main` and a 1600 ms wait after the W5500 reset. Their sum and any PHY-check wait were not traced; **no figure is stated for "time to listening"** | SOURCE `users/main.c:87-89`, `w5500_conf.c:265-271`; total INFERRED |
| `send()` busy-waits for completion and leaves only when the socket leaves its connected states, inside the same loop that runs the scan, and the watchdog is fed only from that loop. A stalled peer can therefore hold the scan until the watchdog resets the chip | SOURCE for the loop (`Ethernet/W5500/socket.c:174-211`, `users/main.c:270`); the duration is INFERRED |
| There is **no Ethernet program-write path**. The FX programming protocol is on `USART1` (19200 baud, with 19200 and 9600 switching in the handshake code). The package's own manual says the RS2 serial-communication instruction is not implemented. GX Works2 over Ethernet is therefore not offered by this tree | SOURCE `users/PLC_Com.c:691-697`, `:1052-1058`, `:1085`, `:1120-1153` (the absence of an Ethernet path is a static finding that can miss things); DOC |

**Modbus map (derived from the address windows; not a copy of the vendor table)**

| Statement (V8.8 only) | Tag |
|---|---|
| Holding registers: `D n` is at **4096 + n** (`D0` to `D7999` at 4096 to 12095; the window's end constant is 12096). Other windows: C at 1280, C200 at 1536, the old special-register window at 1792 to 2047, T at 2048 | SOURCE `users/PLC_CONF.H:640-653`; `users/PLC_Dialogue.h:97` |
| Coils and inputs: S from 0, Y from 1280, T from 1536, M from 2048, C from 3584, the M8000 block from 3840, the high M block from 10240; X inputs (function 02) from 1024 | SOURCE `users/PLC_CONF.H:611-634` |
| Function 04 is a copy of function 03; function 03 checks the window but not the register count; function 0F writes every byte to the same RAM byte; a function 05 write to an unmapped coil **returns success** | SOURCE `MOD/modbus_slave.c:906-937`, `:817-836`, `:845-848`, `:1166-1167`, `:997-1010`; the error assignment in the bit-offset helper is commented out (`:353`) |
| Function 10 uses an 8-bit loop counter and only requires a frame of 11 bytes before it starts; a register count of 256 or more never ends the loop. The 512-byte receive buffer has no bound check on the received size, and a read count larger than the buffer holds would overrun it | SOURCE `modbus_slave.c:1224`, `:1229`, `:1245-1255`, `tcp_demo.c:138-143`, `users/PLC_CONF.H:664`; the hang until the watchdog and the overrun are INFERRED, nothing was sent |
| Exception replies: the TCP channel's byte count is **not reset** before the three exception bytes are appended, and the header's length field is computed from the request. The reply on the wire is therefore malformed. A strict client may treat it as a broken frame | SOURCE `modbus_slave.c:186-201`, `tcp_demo.c:61-86`; the exact wire bytes are INFERRED |
| **No authentication.** Anyone who can reach port 5000 can write Y, M, S, T, C and D. The coil window from 3840 covers the byte the interpreter tests as its run state, so a remote write there can **soft-STOP the ladder, which clears Y and wipes the volatile ranges of the table below**. The combined effect over Modbus was not run | SOURCE for each piece (`users/PLC_CONF.H:611-634`, `users/ladder.c:6311-6322`, `:6570-6583`, `users/PLC_Com.c:174`); the combined effect is INFERRED |
| Modbus is served in the main loop between scans, not inside one, so a multi-register write is likely applied between scans. **Atomicity of a function 10 write with respect to the scan is INFERRED, never proven**; interrupt handlers that write other regions were not excluded | SOURCE for the call order (`users/main.c:190-272`); INFERRED for atomicity |
| The version words are set by a special-register table (`D8001` to 0x5EA8 and `D8101` to 0x3F68). The header comments name 0x5EF6 as the FX2N(C) word. That 0x5EA8 is the FX2N reading GX uses is **INFERRED** from those comments, and what 0x3F68 means is UNKNOWN. **Nothing here says `D8001` or `D8101` can be read over Modbus**: in this tree they sit at array index 0x0C01 and 0x0C65, no Modbus window covers those indices, and the word at holding address 1793 (array index 0x0701) is zeroed on every pass. The identity of address and array index is read from the D and C windows and is INFERRED for those indices | SOURCE `users/PLC_Com.c:106-117`, `:17-18`, `users/PLC_IO.h:11-12`, `users/PLC_CONF.H:39-41`, `:640-653`, `users/ladder.c:6620` |

**Retention and what a STOP clears**

| Range (V8.8 only) | At STOP | At power loss |
|---|---|---|
| D0 to D199 | zeroed on entry to STOP and on every pass while soft-stopped | not in the save map |
| D200 to D600 | stays in RAM | saved only if the retention path and the save trigger work; the save loop covers D200 to D599, while the wipe test is inclusive at its end, so D600 is spared but not saved (INFERRED from the loop bounds) |
| D601 to D7999, **including D7000 to D7029** | zeroed | D7000 to D7029 are in the saved set, so a save made after a STOP may persist zeros over the Ethernet word (INFERRED, not traced to the end) |
| M0 to M511 | zeroed | not saved |
| M512 to M1535 | stays | saved |

SOURCE `users/PLC_Dialogue.h:73-109`, `users/PLC_Other.C:201-325` (save loop for D at `:221-222`,
read loop at `:279-280`, wipe at `:298-325`), `users/ladder.c:6570-6597`. Counters and timers follow
the same pattern (`users/PLC_Other.C:307-318`) and are not itemised. The retention path is an
external memory on SPI selected by a build switch (`users/PLC_CONF.H:22`, `users/fr.c`; a source
comment calls it ferroelectric); **whether this board has any such chip is UNKNOWN**, and the empty
coin-cell footprint in the photo says nothing either way (INFERRED). The save is triggered by a
supply-voltage detect or by writing the value 8250 into `D8250` (`MOD/bsp_timer.c:287-323`,
`users/PLC_CONF.H:289`), and it **clears Y first, then saves**. The consequence for the draft
ladder under `head-plc/` is recorded in `head-plc/INTERFACE.md` section 10; it is INFERRED and
changes no word or offset.

**Interpreter hazards (SOURCE for each line; the effect on `head_v0` is INFERRED, nothing was run, and `head_v0` is not called broken)**

| Statement (V8.8 only) | Tag |
|---|---|
| An **unknown opcode raises no flag**. The default branch calls the error routine and advances one word; the flag-setting line in that routine is commented out, and only `D8012` and `D8067` to `D8069` are written. The operands that follow are then read as opcodes, so the outcome is indeterminate | SOURCE `users/ladder.c:146-153` (flag line at `:148`), `:6169`; the indeterminate outcome is INFERRED |
| Two transfer flags (`Transfer_bit`, `Transfer_bit1`) are set to 1 at several sites and **never cleared** anywhere. After a bit-device operand has been decoded, later block moves can use a different stride | SOURCE `users/ladder.c:828-836`, `:920`, `:1022-1025`, `:1195`, `:1322-1325`, `:1474-1481`, strides at `:2267`, `:2297-2300`, `:2336-2347`; the practical effect is INFERRED |
| A third flag (`Flag_bit`) is set to 0 by bit-device operands (`K#M`, `K#Y`, `K#X`) and reset to 0xFF in some other handlers, **not** by the block-clear instruction, which tests it before choosing between clearing words and clearing bits | SOURCE `users/ladder.c:68`, `:688`, `:734-741`, `:1718-1737` (test at `:1725`), `:2435-2646`, `:2895`; whether a ladder can reach the bit-clearing path is INFERRED |
| 16-bit arithmetic is signed, wraps silently and has no carry handling. The order of operands in the subtract is **not asserted here**: the source line leaves it to C's evaluation order, so it is a bench test and not a statement | SOURCE `users/ladder.c:1293-1295`, `:2914-2922`, `:3394-3403` |
| The first-scan relay `M8002` pulses on **every** STOP to RUN as well as at power-up, because the stop path clears the "has scanned" state | SOURCE `users/ladder.c:6213`, `:6339-6343` |

**Boot, watchdog and outputs**

| Statement (V8.8 only) | Tag |
|---|---|
| After every reset, including a watchdog reset, `main` busy-waits (coded as 2000 ms; the real duration depends on the clock and was not measured) and only then configures the output pins. What a pin does in that window follows the MCU's reset state (floating inputs) and the board's own pull circuits | SOURCE `users/main.c:87-89`, `users/PLC_timer.c:33-41`; the floating state is INFERRED from general STM32 knowledge; the board's pull circuits are UNKNOWN |
| The independent watchdog is about 3 s (prescaler 32, reload 3750), fed only from the main loop, and its init returns without starting the watchdog if the low-speed clock never reports ready. The hard-fault handler only increments a counter and returns, so a persistent fault re-enters it without progress, and outputs hold their last values until the watchdog fires | SOURCE `users/main.c:62-79`, `:270`, `users/stm32f10x_it.c:56-62`; the holding of the last values is INFERRED |
| Outputs are written once per scan from the Y image. A RUN to STOP by the switch clears Y within one scan. During a program download with the switch on RUN, the soft-stop path skips both the Y clearing and the volatile-range wipe, so outputs keep their last state (the switch-STOP path clears regardless). If the switch is on RUN at power-up the stored program starts by itself | SOURCE `users/ladder.c:6347-6348`, `:6570-6579`, `:6585-6591`, `users/PLC_Com.c:174`, `:691-697` |
| Losing Ethernet or Modbus traffic has no effect on the outputs that was found: nothing in the loop watches for silence, so outputs keep their last value. A brown-out save clears Y first (see retention) | INFERRED (static reading; absence of a path) |
| Input polarity differs between two groups in the code (X0 to X13 read 1 when the pin is high, X14 to X24 when it is low), while the schematic draws one input circuit for all. **Input polarity on any clone is therefore a bench measurement** | SOURCE `users/PLC_IO.C:226-248`; DOC |

**Pulse engine facts (they predict a 2-channel source and say nothing about 16 axes)**

- The pulse train comes from a hardware timer, but counting and stopping are done in the
  update-interrupt handlers, so the stop point jitters, the last pulse may be partial, and the
  count may be off by one (SOURCE `users/pwm_output.c:298-319`, `:445-466`; the consequence is
  INFERRED and needs a counted bench test).
- The PLSY frequency operand is a signed 16-bit value (at most 32767 Hz), and PLSY does not manage
  direction; the ladder drives DIR as an ordinary Y (SOURCE `users/ladder.c:1293-1295`,
  `:4109-4135`).
- The timing constants assume a 72 MHz clock while the system-clock file builds for 56 MHz, so if
  the switch were turned on the real frequency would be about 0.78 of the command (SOURCE
  `users/pwm_output.c:776-801`, `CMSIS/system_stm32f10x.c:114-115`; the ratio is INFERRED
  arithmetic, nothing was run).
- Home and limit inputs have no interrupt or hardware path to the pulse timer (the interrupt file
  holds only includes and four macros, its functions commented out). A stop is the ladder ceasing to
  drive PLSY, after the input filter and at least one scan (SOURCE `users/EXTI.C:1-19`, `:54-57`;
  the latency is INFERRED).

**The V3.1 schematic (a different board)**

The schematic PDF is for the V3.1 board, not the owner's. It draws inputs as optocouplers fed from
24 V through a resistor (sink type: an input is on when its terminal is pulled to 0 V), a fast
optocoupler on four inputs, and outputs as three ULN2803-class arrays with their common on 24 V
(DOC, page 1). The owner's photo is read as showing a separate small power part per output
(INFERRED, low confidence at screenshot resolution), so **the V3.1 output stage must not be
assumed for this board**. It is useful only as a checklist of what to measure: sink or source,
the return diode, the input resistor. The schematic's folder name suggests an RE or VE part, which
is a naming remark and not evidence.

### 24.4 The identification order (cheapest first; every step can end the work early)

No step connects the board to the machine and none sends anything the tools were not already
tested to build. The order mirrors `head-plc/tools/PROBE-README.md` ("First contact order"), which
carries the tool-level detail. Bench-laptop rules are those of `HEAD-PLC.md` section 4.3 and the
kit, unchanged: a separate laptop, the board alone on a current-limited bench supply, a direct
cable, the machine network unplugged and the adapter disabled, a static laptop address that is not
192.168.1.116, 192.168.1.106 or 192.168.1.88, and nothing from the seller installed on the machine
PC. "Read-only" is an intention, not a guarantee, on undocumented firmware.

| Step | Power | What | What the outcome means |
|---|---|---|---|
| 1 | off | Macro photos with low raking light and a ruler: the big chip, the 48-pin chip beside the RJ45, the 16-pin parts by the headers, one output part, the back of the board, the date or revision line near the axis arrows, any label or QR, the cable bag | An STM32F103xx marking keeps the Chuanrenji hypothesis alive (the pin map and pulse engine still differ). STM32F4, GD32F4 or another part makes the F103 images irrelevant. A W5500 legend on the 48-pin chip names the Ethernet chip |
| 2 | off | The seller's written answer to questions 16 to 26 (`HEAD-PLC.md` section 8). Send 16 first; then 17, 19 and 21; send 26 only if the answer to 16 names that project | "Our own code", "based on Chuanrenji" or "another project" decides which hypothesis stays. A spoken answer is not evidence |
| 3 | on, Part C of the kit | First power on the bench supply with a current limit. Watch the link and activity LEDs, wait at least 10 s, capture only, send nothing. The laptop's own background packets are not this tool | A MAC with the prefix 00:08:DC is a W5500 vendor prefix and a **weak** signal. Silence refutes nothing, since that family starts with Ethernet off |
| 4 | on, conditional | GX Works2 "connection test" on the bench laptop only, **and only after the seller has stated in writing what the mini-DIN port is, its pinout, and the cable**. No read of the program, no download, no remote RUN or STOP. Record the PLC type name GX shows | Only the PLC type name GX reports. Raw reply bytes are visible only with a logic analyser on the serial line |
| 5 | on | `discover` from `plc_probe`, unchanged. It sends frames only to an open port that is 502, 5551 or 6551; if only 5000 is open it makes one connect and closes it | Port 5000 open with 502, 5551 and 6551 closed keeps the V8.8 hypothesis alive |
| 6 | on, conditional | `identify --family crj`: **specified, not built, not run** (`head-plc/tools/PROBE-README.md`, "Planned mode"). Only if a trigger holds: 5000 is open, the seller names that family or Modbus on 5000 in writing, or the chip is an STM32F103. Five fixed reads, unit 1, one at a time. Note the RUN/STOP switch position | Evidence for and against, **never identity** |

The five reads, in sending order, and what each is for (V8.8 only; HYPOTHESIS until the board
answers):

1. Holding 4096 (`D0`), one word: only whether unit 1 answers on 5000. No answer means the unit,
   protocol or Ethernet setup differs, and the work stops there.
2. Holding 11096 (`D7000`), 23 words: after a normal boot in RUN the first word reads 0x8000 and
   the rest the defaults of §24.3. A full match is a family signal, not an identity. After any STOP
   the block reads zero, and that is **not** evidence against the family.
3. Coils 3840 to 3847: the run-state byte, expected stable in RUN. Weak.
4. Holding 1793: zero in that tree, and **weak** (any unused memory reads zero); 0x5EA8 or 0x5EF6
   there means a different map.
5. Holding 3073, last: in that tree an exception 02 whose length field disagrees with its bytes.
   A reply with a correct length means different or fixed firmware; a data reply means a
   different map. It goes last because the stack's state after an error reply was not tested.

**Only two of the five are family-specific signals**: the `D7000` block layout and the
exception-length quirk. The others are weak by design.

**Outside this order.** Reading the MCU's identification code and read-protection byte over a
debug probe is a **separate decision** with no bench card, and it needs its own docs-first entry
before it is done. A PROPOSAL for what that entry would have to say, not a decision: an official
ST-Link only; connect-under-reset and read the identification code and the protection byte, nothing
else; no erase, no unprotect, no program, no option-byte change; if protection is on, stop there
and ask the seller for the firmware; nothing from the package's flashing tool or its zip. Until
then a macro photo of the chip is enough.

### 24.5 The five STM32F4 screenshots are third-party sales material

Five screenshots of a source-code project for an STM32F4 controller reached this session. They are
**third-party sales material**: an advertisement for a source project from a seller who is not
the board's seller (the board's seller has supplied no files). Their provenance is **UNKNOWN**; they
are **not PRECEDENT** (a clone family's documented behaviour) and **not SEEN** (the owner's photo).
Their statement that the project is "for this board" is that seller's claim and **untested**.

What is visible in them is a similarity of naming style on the silk of the board's sibling model,
and a large QFP chip on both. They hold no data about axes, the pulse engine or a protocol. This
**weakens an earlier remark that the board "looks like the same family"**, which is withdrawn.
Whether that F4 project has 16 axes, and whether it carries a licence lock, is UNKNOWN. The F4
project is a **second unproven candidate** with the same standing as the V8.8 tree: neither is this
board's firmware until the chip marking or the seller's written answer says so. The pre-payment
questions already drafted for that project's seller (kept outside this repository, per the
analysis report) **remain the gate before any payment**.

### 24.6 What the package settles, and what it does not

| Holds only if a match is proven (defer until then) | Holds in every case (keep, even if this board has nothing to do with the package) |
|---|---|
| The transport profile (port 5000, unit 1, holding offset 4096); the address map of §24.3 | One request at a time on each connection |
| Host link (`plc_link.py`, not changed): tolerating a reply with a wrong length field as a rule | No write, coil or register, to a PLC that is not identified |
| The STOP and retention table; the `D7000` block; the old special-register window | A read cap of 125 and a write cap of 123 registers |
| Coils 3840 to 3847 as the run byte | The two-step mailbox with the sequence word written last |
| The socket count and the keep-alive picture | A "config lost" indication when status reads zero, the boot count changed, or the check word disagrees |
| The whole `identify` mode, apart from tolerating an exception reply | Every block instruction (block clear, block move, fill, 32-bit move) tested on the board, with a distinguishable pattern and in the same instruction order as the real ladder, before it is trusted |
| The warning not to load the draft ladder `head_v0` onto this family | Scan time measured with a free-running counter read between two timestamps, not by trusting a scan-time register |
| | Output state measured at reset, STOP and link loss |
| | Do not flash; do not copy code or the Keil string; identify passively first; ask the seller the generic questions (MCU, read protection and encryption, backup, pulse engine, behaviour at STOP) |
| | The probe's receive-side tolerance of a 9-byte Modbus exception reply whose length field is wrong: BUILT in `head-plc/tools/plc_probe.py` (2026-11-02, covered by `TestExceptionLengthTolerance`). It is match-independent, adds no frame, port or send path, and every other short reply stays unrecognised. The cause on any board is INFERRED, and SOURCE for the V8.8 family only (§24.3) |

**Gates.** No gate from G0 to G8 closes. G0, G1, G2, G7 and G8 are untouched (the package says
nothing about the E-stop's reach, the burn cause, the pulse header, or first motion, and the
second half of G7 is still the owner's undecided stop arrangement). **G3 is sharpened, not
advanced**: it now has named things to ask about and measure (the boot window with unconfigured
pins, the brown-out clear, the download hold, link loss, STOP, auto-run at power-up). The owner's
hold-or-drop decision still comes first, and a timeout in a ladder is an interlock inside an
uncertified device, not a safety function. **G4 gains nothing**: the V8.8 pulse engine is compiled
out and has two channels. **G5 gains a testable hypothesis** (eight sockets, one served per pass,
no keep-alive, strict one-request-at-a-time), not a result for this board. **G6 gains hazards**: a
STOP that zeroes the status, config and mailbox words, an exception reply that cannot be taken as a
sign of life, and a blocking `send` that can hold the scan until the watchdog.

**Residuals, restated, not softened.** The E-stop is single-channel and needs a person; there is
no external device monitoring and no guard interlock; no controller or drive enforces a travel
limit, and the soft limits live only in the server; `UnverifiedRotationFeedback` is active
(`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`) and concerns
the R axes whose motors were just swapped; Y1/Y2 racking is undetected; the vendor boards
acknowledge nothing, and for the head leg that note is rewritten only after a bench proof; Z is
open loop, a pulse count is a commanded position, and a Z height is a belief. Whether a Z carriage
holds or falls when its driver loses power is UNKNOWN. The head leg of a stop reaches no device
today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is
unrecorded; output state at STOP is unknown; the burn cause is unknown; a stop must reach three
controllers over three links and the arm gate and admission check are per command, not per link.
The PLC is an uncertified device with opaque firmware and unknown retention, and the V8.8 stack
shows what unauthenticated Modbus writes can do (§24.3), including a write that can soft-STOP the
ladder. The full list is in `docs/SAFETY-RESIDUALS.md` (2026-11-02), which restates the 2026-11-01
items without shortening them. **No safety function is claimed anywhere in this section.**

⚠ **Not done by this section.** This section changed no code, test or tool; `identify --family crj`
is not built and not run; no `MigrationGap` rows are written; nothing was run in GX Works2, on
Windows or on the PLC; no packet was sent to any machine address. A receive-side tolerance for a
9-byte Modbus exception, and a guard so that a normal 8-byte reply with no byte count is classified
instead of raising an `IndexError`, were written afterwards in `head-plc/tools/plc_probe.py` (same
branch, same day); neither adds a frame, port or send path. The PLC is still in its box.

Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-02, heading at line 5100) first, per `CLAUDE.md`.
Working document: [`docs/HEAD-PLC.md`](HEAD-PLC.md).

---

## ⚠⚠ §25 The head PLC's maker documents arrived (F3U manual, factory board diagram, factory register table, seller chat answers, 2026-11-02): DOC and CHAT evidence, nothing measured, nothing fitted; the V8.8 rows of §24 are a different lineage

**READ ONLY. NOTHING FITTED, POWERED, CONNECTED, MEASURED OR SENT.** Every statement below is what a
document or a seller says. None of it is something this board was seen to do, and no gate is
passed from it. The head PLC stays **NO-GO for fitting until G0 to G8 pass**. Logged first in
`docs/SAFETY-RESIDUALS.md` (2026-11-02, later entry, heading at line 5141; and, for §25.14, the entry of 2026-11-02 later again, heading at line 5209), per `CLAUDE.md`. Working
document: [HEAD-PLC.md](HEAD-PLC.md) (§1.3 gates re-read, §6.1 rules R6 to R8, §8.1 to §8.3
questions and replies, §10 evidence rows, first contact and stage plan).

Tags used here, besides those of §23 and §24: **DOC** means, in this section only, a document the
owner received for this PLC and states is the maker's and exact for his board (the F3U manual, the
factory board diagram, the factory per-channel register table, the factory photos). **CHAT** is a
one-line answer from the seller shop in a chat. **INFERRED**, **UNKNOWN** and **SOURCE** keep their
earlier meanings. The DOC rows of §24 are DOC (V8.8) and are not touched by this section.
Page numbers are **PDF page indices** of the manual. Nothing is tagged MEASURED. Nothing from the
manual or the images is copied here beyond short Chinese labels; the text is paraphrased with page
numbers and file names. No probability is attached to any verdict.

### 25.1 The sources, their labels, and one scope note

| Source | What it is | Label | Where |
|---|---|---|---|
| The manual | 117-page Chinese "F3U series" instruction and programming manual. Revision record V1.0 2019-11 and V1.1 2020-01 (the latter adds Ethernet and CAN). It names no maker ("our company"), no firmware version and no board | DOC | `f3u2.pdf`; revision record on p.1 |
| Factory board diagram | Terminal layout of `F3U48-32-16H-CANOPEN` with a feature list, the 16 pulse and direction pairs, the per-channel flag and register bases, a driver wiring sketch, an input wiring sketch and a valve wiring sketch | DOC | `factory_board_diagram_F3U48-32-16H-CANOPEN.jpg`; enlargements `crop_pulse_headers_pairs.png`, `crop_channel_MD_table.png`, `crop_outputs_power.png`, `crop_feature_text.png` |
| Factory per-channel register table | The layout inside a channel block, columns Y0 to Y7 | DOC | `seller_register_table_8_channels.jpg` |
| Factory photos | Callouts for the RUN/STOP switch, the USB-A "U-disk download port", the 16 pulse plugs, the 485-1 terminal, the 422 mini-DIN, the RJ45, the 485-2 and CAN terminal, the IO expansion header, the power terminals | DOC | `factory_photo_runstop_usb_headers.jpg`, `factory_photo_connectors.jpg` |
| Seller chat | Short answers from the seller shop (Dongguan Zhongye Electronic Industrial Control), about 05:19 to 05:32 UTC on 2026-11-02 (13:19 to 13:32 China time) | CHAT | `seller_chat_1_rate.png` to `seller_chat_5_password_same_as_mitsubishi.png` |
| The owner's statement | The documents are from the maker, exact, and confirmed for his board | owner's statement; the reason for the label DOC | said twice, 2026-11-02 |
| The readout | The owner's Persian summary of the above | consistent with this section, with additions listed in 25.4 and 25.5 | `/mnt/project-files/head-board-burn/factory-docs-readout-fa.md` |

The evidence files are kept outside this repository. A DOC or CHAT fact is never tagged MEASURED.

**DOC scope note, recorded once.** The owner's board silk reads `F3U48-30-16H-4AD-2DA-2T-USB-Ethernet`
(48 inputs X0 to X57, 30 general outputs Y40 to Y75). The diagram is for the sibling
`F3U48-32-16H-CANOPEN`: 48 inputs, 32 general outputs (Y40 to Y77), a text line that says two analog
inputs where the silk's name says 4AD, thermocouple terminals T1 and T2 (consistent with the silk's "2T",
which no page defines), and a CAN bus. No page of the manual carries the board's own name; the nearest
entry (p.9) and the F3U48 device table (pp.17 to 19) are annotation overlays on other templates. The
owner states that the manual and the diagram apply to his board, so the facts below are DOC for it. (The
board in the factory's own photo, `factory_photo_connectors.jpg`, carries a silk line that reads, at low
resolution, `F3U48-32-16H-4AD-2DA-USB-Ethernet`: the same family with 32 outputs and no `2T`. That is a
reading of small print, recorded here as one more datum for the same note.) The
two outputs the silk lacks are not identified (the silk range Y40 to Y75 would leave out Y76 and Y77, which
is a reading, not a statement).

**Reading quality.** The manual was read from its page images; its text layer is partly garbled and the
images win. The model tables on pp.2 to 9 and several headings carry annotation overlays, so numbers taken
from them are weak, and the readout marks them. Of 360 page-cited facts, 222 were confirmed by an independent
verifier, 83 were corrected (the text below uses the corrected form), 55 were read clearly but not independently
confirmed, and none was refuted; two further claims were not checkable from the pages and are not used.

### 25.2 The channel table: 16 pulse channels, each with a direction output

Device numbers are octal, as on the silk. The pairing is **pulse Yn with direction Y(n+0o20)**
(`crop_pulse_headers_pairs.png`: the header blocks read `Y20 Y0`, `Y21 Y1`, ... `Y37 Y17`). Flag and
register bases are read from `crop_channel_MD_table.png`; the same table gives the D base with the
same digits as the M base. The block bases are **not monotonic** (Y4 follows Y3 at 8410 after 8370; Y14 to Y17
sit at 8260 to 8290), so a block is never computed from the channel number.

| # | Pulse | Direction | M flag base | D base (current value, 32 bit) | M span, D span | Layout inside the block |
|---|---|---|---|---|---|---|
| 1 | Y0 | Y20 | M8340 | D8340 and D8341 | M8340 to M8349, D8340 to D8349 | table of 25.3 (DOC) |
| 2 | Y1 | Y21 | M8350 | D8350 and D8351 | 8350 to 8359 | DOC |
| 3 | Y2 | Y22 | M8360 | D8360 and D8361 | 8360 to 8369 | DOC |
| 4 | Y3 | Y23 | M8370 | D8370 and D8371 | 8370 to 8379 | DOC |
| 5 | Y4 | Y24 | M8410 | D8410 and D8411 | 8410 to 8419 | DOC |
| 6 | Y5 | Y25 | M8420 | D8420 and D8421 | 8420 to 8429 | DOC |
| 7 | Y6 | Y26 | M8430 | D8430 and D8431 | 8430 to 8439 | DOC |
| 8 | Y7 | Y27 | M8450 | D8450 and D8451 | 8450 to 8459 | DOC |
| 9 | Y10 | Y30 | M8470 | D8470 and D8471 | 8470 to 8479 | **INFERRED** |
| 10 | Y11 | Y31 | M8480 | D8480 and D8481 | 8480 to 8489 | **INFERRED** |
| 11 | Y12 | Y32 | M8490 | D8490 and D8491 | 8490 to 8499 | **INFERRED** |
| 12 | Y13 | Y33 | M8500 | D8500 and D8501 | 8500 to 8509 | **INFERRED** |
| 13 | Y14 | Y34 | M8260 | D8260 and D8261 | 8260 to 8269 | **INFERRED** |
| 14 | Y15 | Y35 | M8270 | D8270 and D8271 | 8270 to 8279 | **INFERRED** |
| 15 | Y16 | Y36 | M8280 | D8280 and D8281 | 8280 to 8289 | **INFERRED** |
| 16 | Y17 | Y37 | M8290 | D8290 and D8291 | 8290 to 8299 | **INFERRED** |

- The bases of all 16 rows are DOC (diagram). Only the layout of the rows 9 to 16 blocks is INFERRED
  (25.3). The spans in the table are arithmetic on the `+0` to `+9` layout and do not overlap one another or
  the shared devices of 25.3. They do overlap the manual's COM2 serial registers in two places, both listed in
  25.4: the Y4 block (`D8410` to `D8419`) and the `+8` words of the Y6 block (`M8438`, `D8438`).
- Rates (CHAT): "the first 8 axes 300k, the last 8 axes 200k" (前8轴300k，后8轴200k). That the first 8 are
  rows 1 to 8 (Y0 to Y7) and the last 8 are rows 9 to 16 (Y10 to Y17) is **INFERRED** from the numbering;
  the chat says axes, not outputs. The manual's preface (p.1) says units above 40 points have 8 outputs at
  300 kHz, which fits the first group.
- The diagram's feature list says interpolation is supported on the **first 8 axes** (`支持前8轴任意插补`).
  That limit is DOC for the diagram's model. The manual's own interpolation instructions name outputs only
  as "X axis" and "Y axis" operands (pp.61 to 67).
- Each header block on the diagram reads `+ Y(dir) Y(pulse) +` (25.9). The pairs above are the only
  pairing the documents give for this board.

### 25.3 The register layout inside a channel block, and its INFERRED part

**Layout (DOC)**, from the factory table for the columns Y0 to Y7 (`seller_register_table_8_channels.jpg`),
shown for the Y0 block with base `b` (M side `M8340`, D side `D8340`). Labels are the table's.

| Offset | M device (Y0 example) | D device (Y0 example) |
|---|---|---|
| +0 | `M8340` pulse output monitor (BUSY/READY, 脉冲输出中监控) | `D8340` and `D8341` current value [PLS], 32 bit |
| +1 | blank in the table | (the +1 word belongs to the current value) |
| +2 | `M8342` origin return direction (原点回归方向指定) | `D8342` base speed |
| +3 | `M8343` forward limit (正转极限) | `D8343` and `D8344` maximum speed |
| +4 | `M8344` reverse limit (反转极限) | (second word of the maximum speed) |
| +5 | `M8345` near-point (DOG) signal logic invert | `D8345` creep speed |
| +6 | `M8346` zero-point signal logic invert | `D8346` and `D8347` origin return speed |
| +7 | `M8347` interrupt signal logic invert | (second word of the origin return speed) |
| +8 | `M8348` positioning instruction driving (定位指令驱动中) | `D8348` acceleration time, ms |
| +9 | `M8349` pulse stop command (脉冲停止指令) | `D8349` deceleration time, ms |

Words and flags the table lists **once for all channels**: `M8029` instruction end flag, `M8329`
instruction abnormal end flag, `M8338` acceleration and deceleration on or off, `M8336` interrupt input
designation valid, `D8336` and `D8337` interrupt input designation, `D8158` and `D8159` ZRN origin-return mode
select, `D8300` to `D8307` origin return position offset with direction (ZRN; one per channel Y0 to Y7). Per
channel, outside the blocks: the user interrupt input flags `M8460` to `M8463` (Y0 to Y3) and `M8440` to
`M8443` (Y4 to Y7), and the change-during-run words `D8460.n` (change target position) and `D8461.n` (change
pulse frequency), bit n = 0 to 7 for channels Y0 to Y7. The table labels these and the manual does not
describe how they work. The units are those printed: milliseconds for the two ramp times and pulses ([PLS]) for the
current value; the speed rows carry no unit label, and 32-bit width is implied only by the merged cells.

**The part that is INFERRED.** The factory sent the table for Y0 to Y7 only. For Y10 to Y17 the diagram gives
only the M and D bases (rows 9 to 16 of 25.2). **That each of those blocks has the same +0 to +9 layout is INFERRED**
and stays so until a bench check (read the +0 and +8 flags and the current value while running one
channel, on the bench, nothing connected). The following are **not given at all** for Y10 to Y17 and are not
guessed: a ZRN offset register, a ZRN mode digit position (`D8158` and `D8159` are two registers; that they hold
four-bit digits for at most 8 channels is arithmetic, INFERRED), a user interrupt flag, and a change-during-run
bit. Until the bench, no ladder uses ZRN with an offset, DVIT with an interrupt, or change-during-run on
Y10 to Y17.

### 25.4 Where the sources disagree, and the basis chosen

Where the manual contradicts itself or the factory, the stated **basis is the factory table or diagram**. Each
row says what the manual says, with pages.

| Item | The manual says | The factory says | Basis | Consequence |
|---|---|---|---|---|
| Acceleration and deceleration time registers | p.56 (the DVIT example for Y000): `D8348` acceleration, `D8349` deceleration. Special-device tables pp.68 to 70: `D8348` deceleration, `D8349` acceleration | `D8348` acceleration time, `D8349` deceleration time | the factory table (which agrees with p.56) | A swapped pair is a bench check: time one ramp each way |
| ZRN origin-return mode register | p.44 diagram: `D8148`, with digits labelled Y7, Y6, Y1, Y0. p.44 text, the examples on pp.45 to 47 (`HFFF0`, `HFFF1`, `HFFF2`) and the tables pp.69 to 70: `D8158` and `D8159` | `D8158` and `D8159` | `D8158` and `D8159` | The digit positions for Y10 to Y17 are not documented |
| ZRN origin offset | p.46: `D8380` (Y0), `D8381` (Y1), `D8382` (Y6), `D8383` (Y7), which are also the RS2 channel-1 header and trailer registers (pp.104, 108). Tables pp.70 to 71: `D8300` to `D8303`, repeated under Y4 to Y7 (p.71) | `D8300` to `D8307`, one per channel Y0 to Y7 | `D8300` to `D8307` | No offset register is given for Y10 to Y17 |
| Per-channel blocks and the user interrupt row | 8-channel table (pp.70 to 71): Y4 M8440, Y5 M8450, Y6 M8460, Y7 M8470. 4-channel tables (pp.68 to 70): columns Y0, Y1, Y6, Y7 at 8340 to 8370. User interrupt row (pp.69 to 70): `M8380` to `M8387`. In the 8-channel table the Y6 block `D8460` to `D8469` would cover the words the factory uses for change-during-run | Y4 M8410, Y5 M8420, Y6 M8430, Y7 M8450, eight more channels (25.2); user interrupt `M8460` to `M8463` and `M8440` to `M8443`; `D8460.n`, `D8461.n` | the factory table | A block is taken from the factory table, never from the manual's tables and never from the Y number |
| Direction pairing | Examples "Y0 direction Y2" (p.46, repeated on pp.62, 64, 67) and "Y1 direction Y3" (pp.62, 64), with the remark that the direction signal is fixed by the board silk (pp.62, 64); pp.45 and 47 use Y0 without naming a direction. The 8-channel table lists Y2 and Y3 as pulse channels (p.70). All of these are 4- and 8-channel models | pulse Yn with direction Y(n+0o20) | the diagram | **Never copy a manual example's direction number into the 16H ladder** |
| Selectable pulse outputs | Footnotes on pp.44, 48, 52, 54, 55, 59: Y000 and Y001, Y002 to Y005 (80-point FX3U), Y006 and Y007 (80-point and 32/48-point FX3U), nothing above Y007 | 16 pulse outputs Y0 to Y17 | the diagram and CHAT | **Whether DRVI, DRVA, PLSV, ZRN, DSZR, DVIT, PLSY and PLSR accept Y10 to Y17 is not documented**; the first bench check |
| COM2 serial registers against the Y4 block | RS2 channel 2: header `D8410` and `D8411`, trailer `D8412` and `D8413`, sums `D8414` to `D8416` (pp.104, 107, 108); `D8419` is listed as a read-only operation mode display (p.102, scope unstated). The diagram names `D8400` as the 485-2 format register | Y4 block `D8410` to `D8419` | **none chosen** (DOC against DOC; found by comparing the two, not listed in the readout) | No RS or RS2 instruction and no COM2 setting is used until a bench read shows what `D8410` to `D8419` hold; the effect on Y4 is INFERRED, not seen |
| COM2 error registers against the Y6 block | COM2 communication-error latch `M8438` and error code `D8438` (p.86; p.107 pairs `M8063` with `M8438` as the serial communication error flag). The cited pages name no other word of the Y6 span | Y6 block `M8430` to `M8439`, `D8430` to `D8439`: at the `+8` offset `M8438` is the positioning-instruction-driving flag and `D8438` the acceleration-time register (25.3, DOC for Y0 to Y7) | **none chosen** (DOC against DOC; found by comparing the two, not listed in the readout) | No RS or RS2 instruction and no COM2 setting is used until a bench read of `M8438`, `D8438` and `D8439` (T15). The Y6 busy flag `M8430` (`+0`) is **not** in the collision, so the filled `axis_pins.json` is unaffected; the effect on the Y6 driving flag and ramp word is INFERRED, not seen. The ladder may later write a Y6 ramp word, which is why this is recorded |

Other places the manual disagrees with itself, none of which touches a register the ladder would use: the number of ZRN
origin-return modes (3 on p.44, 4 in the footnote of the model tables pp.2 to 9; DSZR has four start cases, pp.49 to
50); `DRVR` and `DRVI2` in the model tables against `DRVA` and `DRVI` in the instruction list (pp.2 to 9 against p.23);
retentive capacity 16k words (p.1) against 65,000 (pp.6, 7, 9); program size 32k steps (p.1, p.9) against 64,000 steps
(diagram); COM0 as RS232 (p.71 text) against RS422 (the model tables, and the diagram's "422" mini-DIN). The pin table of p.71
is hand-edited and cannot be used.

### 25.5 Rates

| Source | What it says | Label |
|---|---|---|
| Seller chat | First 8 axes 300k, last 8 axes 200k. The question also asked whether 400K, 500K or the manual's figure was right and whether there is a total pulse limit or a CPU-load limit; **those parts got no answer** | CHAT |
| Board silk | "16AXIS 400K" | owner's photo (SEEN, §23.2) |
| Diagram text | "sixteen 500K differential pulse outputs" (十六路500K差分脉冲输出) | DOC |
| Manual preface p.1 | Units of 40 points: 4 outputs at 300 kHz; above 40 points: 8 outputs at 300 kHz | DOC |
| Model tables pp.2 to 9 | 4 x 300K (pp.2 to 4), 8 x 500K (p.6), `10*500K+6*1M` on p.9 where the "10" is an annotation over a printed "8" | DOC, weak (overlays) |
| Instruction operands pp.43, 51, 55 | Frequency 10 to 32,767 Hz (16-bit) and 10 to 200,000 Hz (32-bit) for ZRN, DRVI, DRVA, DVIT | DOC |
| PLSV pp.58, 60 | Frequency operand -32,767 to +32,767 Hz (16-bit) and **-999,999 to +999,999 Hz (32-bit)**, the sign being the direction (p.58); the page does not say how a value above the maximum-speed register is treated. Initial values: maximum speed 200,000 Hz, base 0 Hz, acceleration and deceleration 100 ms (p.60); the page does not say whether the maximum can be raised | DOC |
| Interpolation pp.61, 63 | A warning that if the parameters make any single axis exceed 200K the interpolation "does not run correctly" (EXTR K0 and K1; none for K2) | DOC |
| High-speed input p.25 | 200 kHz is the **input** limit, not an output rate | DOC |

**Planning ceiling for this repository: 200 kHz per axis.** That ceiling is this repository's own choice (the nearest documents are the CHAT 200 kHz for the last eight axes, the 200K interpolation warning and the 200,000 Hz operand range of four instructions). It is **not** a limit the board is documented to enforce: PLSV takes a wider operand range, and nothing in the documents makes the board stop a ladder that commands more. Simultaneous 16-axis operation at any rate, and any total or CPU-load limit,
are **UNKNOWN** until the bench. For scale, the head's assumed needs in `docs/HEAD-PLC.md` §2.1 (Z about 1.0 kpps, R about 5.9 kpps,
both labelled assumed) are far below the ceiling; the ceiling matters at the speeds the project wants.

### 25.6 The instruction list and its operand gaps

- **Names present** (p.21, p.23, p.24, the quick-reference list of chapter 4, which gives names and short labels only, with no per-model support
  column): high-speed group PLSY (脉冲输出), PWM (脉冲调制), PLSR (带加减速的脉冲输出); positioning group DSZR, DVIT, TBL, ZRN, PLSV, DRVI,
  DRVA, EXTR 0, EXTR 1, EXTR 2; counters and compare REF, REFF, MTR, HSCS, HSCR, HSZ, SPD; Modbus IVRD (function H03), IVWR (H06 or
  H10), IVMC (H17) and ADPRW (the generic one); the watchdog instruction WDT (p.20). Also the Ethernet socket instructions FLCRT,
  FLDEL, FLWR, FLRD, FLSTRD (pp.110 to 113).
- **Operands described in chapter 6:** ZRN (FNC 156; speed, creep speed, DOG input, pulse output; **no direction operand**; pp.43 to 47),
  DSZR (FNC 150; 16-bit only; DOG, zero signal, pulse output, direction output; **no speed operands**; pp.48 to 50), DRVI (FNC 158)
  and DRVA (FNC 159) (pulse count, frequency, pulse output, direction output; pp.51 to 54), DVIT (FNC 151; pp.55 to 58), PLSV (FNC 157; signed
  frequency, pulse output, direction output; pp.58 to 60), EXTR K0 relative, K1 absolute and K2 two-speed positioning (pp.61 to 67).
- **Operands NOT described:** PLSY, PWM and PLSR. The manual says to see the original FX3U manual (p.19, p.67); the only use shown is a DPLSY
  example in a frequency-control section (p.34, with `M8132`, a continuous count `K0` and no direction operand). The footnote texts for the
  allowed devices of several operands (D2 and S) are missing on pp.44, 48, 52, 53, 55, 59.
- **Standard meaning is not asserted.** The manual defines the instructions only by its own Chinese labels and defers to "the original FX3U manual".
  The diagram says the board is compatible with all Mitsubishi FX3U positioning instructions (兼容三菱FX3U全部定位指令); that is a claim of the
  diagram, and the manual does not support it beyond the names. Here the three IV instructions are generic Modbus function codes (serial only), and
  EXTR 0, 1 and 2 are the maker's labels for linear interpolation and two-speed positioning, so none is assumed to behave like an instruction of the same
  name on another make.
- **Y10 to Y17:** see 25.4. **TBL** and the circular interpolation and G code of the p.9 table have no instruction page.

### 25.7 Hazards the ladder must respect (DOC)

| Hazard | Pages | Consequence for any ladder |
|---|---|---|
| The limit flags are M bits; the manual never says a physical input feeds them | 45, 53, 63, 70 | A limit sensor stops nothing unless the program copies it into the flag (INFERRED from the silence), and the stop is a deceleration. Not a controller-enforced limit |
| ZRN stops from creep speed **without deceleration**; DOG 3 stops at once; the speed must be low | 45 to 47 | Home slowly; the stop point shifts with the creep or return speed |
| A DOG input other than X0, X1, X4, X5 is handled in the scan; the DOG must stay ON long enough to slow to creep | 44, 45 | Only four fast DOG inputs; the others depend on the scan time. For eight Z home sensors this limits fast homing |
| PLSV: never change the sign of the frequency while pulsing; to reverse, set K0, wait for the stop, then change the sign. The listed effects: pulses stop, BUSY goes OFF, the motor does not stop at once, the output runs at the new frequency and direction | 60 | BUSY OFF does not mean stopped. "May damage the machinery" is the manual's wording |
| With `M8338` OFF a frequency change takes effect with no ramp | 59 | A no-ramp step is the ladder's choice to avoid (a stall consequence is INFERRED, not printed) |
| A contact switched OFF in mid-move gives a decelerated stop and `M8029` does **not** operate; the instruction cannot be started again until the deceleration is over | 45 to 47, 52, 54, 57, 60, 68 | A ladder waiting on M8029 never sees an abort; use the BUSY flag and a timeout |
| A limit flag in the direction of travel gives a decelerated stop (immediate for PLSV without ramps) and sets `M8329`; M8029 is not named for it | 45, 53, 54, 58, 60 | `M8329` is the error signal; that M8029 stays off is INFERRED |
| While BUSY/READY of an output is ON, no positioning instruction naming the same output can run, even with its contact OFF; after PLSV frequency K0, wait for BUSY OFF and then one more scan | 53, 54, 58, 60 | Per output number |
| Operand changes during a move are ignored until the next drive | 52, 54, 57 | The factory's change-during-run words are the way, and are undescribed (25.3) |
| An edit made in RUN that changes the ON state of a positioning block decelerates the axis to a stop | 68 | No in-RUN edit while an axis moves |
| DVIT: the interrupt must arrive before 4,294,967,296 pulses or the output stops with M8029 ON; an interrupt in acceleration needs S1 of at least the acceleration plus the deceleration pulses; the interrupt input cannot be shared with a counter, an input interrupt, SPD, DSZR or ZRN; the interrupt input is named only for Y000 | 55 to 58 | DVIT is not used on Y10 to Y17 |
| DSZR cases 3 and 4 run onto or start on a limit switch as part of normal homing | 49, 50 | A limit switch on a Z or R axis would be hit by design |
| EXTR: any axis above 200K does not run correctly | 61, 63 | Interpolation is not planned for the head (Z and R are independent) |
| The output buffer: ordinary Y results reach the pins at the end of the scan; the page does not say whether pulse outputs bypass this | 10 | The latency of a stop through the scan is UNKNOWN |

### 25.8 Ethernet (manual pp.108 to 113, 82 to 83, 109 to 110)

| Item | What the manual says | Label |
|---|---|---|
| Capability | 10M/100M auto, TCP client, TCP server, UDP and Modbus TCP; 8 sockets (the same IP and the same port count as one connection); at most 8 stations whether master or slave; frames are processed once per user-program scan, so speed depends on the scan time (p.108). The physical link is the RJ45 (diagram: "TCP, UDP") | DOC |
| Address registers | Local IP `R30100`/`R30101` (default `HC0A80096`, which decodes to 192.168.0.150), mask `R30102`/`R30103` (`HFFFFFF00`), router `R30104`/`R30105` (`HC0A80001`, 192.168.0.1); all read/write; **no IP-setting instruction**; when a new value takes effect is **not stated**; which register holds the high word is not stated (p.108) | DOC |
| Other registers | `R30106` version (`HF304`, read-only), `R30107` timeout 2000 ms, `R30108` retries 3 (what they govern is not stated), `R30109` to `R30111` MAC (read-only), `R30113` status (bit 0 connected, bit 1 100M or 10M, bit 2 full or half; whether bit 0 means link or a TCP session is not stated) (pp.108, 109) | DOC |
| Socket option words | `R30115` to `R30122` for sockets 0 to 7: bit 15 **1 = closed, 0 = open**, bits 14 to 8 type (0 TCP server, 1 TCP client, 2 UDP), bits 7 to 0 mode (0 programming-port protocol, 3 Modbus TCP slave, 8 Ethernet direct connect, 9 Ethernet search); all read/write (p.109) | DOC |
| Socket ports and peers | Per socket, one local port register followed by two peer-IP registers and one peer-port register: the local port registers are `R30123`, `R30127`, `R30131`, `R30135`, `R30139`, `R30143`, `R30147` and `R30151` for sockets 0 to 7 (socket 0 then has peer IP `R30124` and `R30125` and peer port `R30126`; socket 7 has `R30152` and `R30153`, and `R30154`). `R30155` and `R30156` are reserved but marked read/write. All read/write apart from the read-only items of the previous rows (pp.109, 110). **The whole network configuration block is therefore `R30100` to `R30156`**, and R8 of `docs/HEAD-PLC.md` protects all of it, not only the address and option words | DOC |
| Defaults | Sockets 0 to 3: `H8000`, **closed**. Sockets 4 and 5: `H0000`, **open**, programming-port protocol (type 0 decodes to TCP server; the manual does not say so), local ports `H15B4` = **5556** and `H15AF` = **5551**. Sockets 6 and 7: `H0208` and `H0209`, **open**, UDP, modes 8 and 9, ports `H15B6` = **5558** and `H15B7` = **5559** (pp.109, 110). Local ports of sockets 0 to 3 default to 0; peer IP and port are filled in automatically for a TCP server and for UDP | DOC (arithmetic on the hex values is the reader's) |
| Modbus TCP | Only as protocol mode 3 "Modbus TCP slave" in an option word (p.109). **The TCP port is not stated**; no function-code list, register map or master mode appears for TCP in chapter 8 | DOC |
| Modbus table (serial) | Slave function codes 0x01 to 0x06, 0x0F, 0x10, 0x17 (p.82). Coils: `M0` to `M7679` at 0x0000, `M8000` to `M8511` at 0x1E00, `S`, `TS`, `CS`, **`Y0` to `Y377`** at 0x3300 (read/write), `X0` to `X377` at 0x3400 (read only). Registers: **`D0` to `D7999` at 0x0000**, `D8000` to `D8511` at 0x1F40, `R0` to `R32767` at 0x2140 (p.83; header names FX3U/FX3UC). The table is the serial one and is not split by transport; that it holds for Modbus TCP is not stated. By octal-offset arithmetic (not stated by the manual) `Y40` would be coil 0x3320, `Y75` 0x333D and `X57` 0x342F | DOC; the arithmetic is INFERRED |
| Writable special devices | The p.83 table lists `M8000` to `M8511` (coils `0x1E00` to `0x1FFF`), `D8000` to `D8511` (holding registers `0x1F40` to `0x213F`) and `Y0` to `Y377` in its read/write columns, and only `X` in the read-only column; **no protection, lock or authentication is described anywhere** (p.83, chapter 8). That every device inside those ranges actually accepts a write, and that the serial table holds over Modbus TCP, are **not stated** | DOC (what the table lists); INFERRED (that a write takes effect, and the hazard); shown only by a bench question under R8, never by writing a network or serial configuration word |
| Socket instructions | FLCRT, FLDEL, FLWR, FLRD, FLSTRD; the channel (0 to 7) must be closed in the configuration, so by default only sockets 0 to 3; no return codes or received-byte count are described (pp.110 to 113) | DOC |
| Programming over Ethernet | Mode 0 "programming-port protocol" is the default of the two open TCP sockets, which suggests Ethernet programming or monitoring; **no tool is named** and the only link shown is serial USB (p.74). The diagram's feature list adds that the board supports program download through any communication port (支持任意通讯口下载程序), naming no port, tool or protection (`crop_feature_text.png`); read with the open sockets, that makes a **network program write a documented possibility, not a ruled-out one** (the reading is INFERRED). What it permits over the network is not stated | DOC; the reading is INFERRED |
| Not described | Cable pull, socket drop, keep-alive, link-loss output behaviour, a recovery after a wrong IP or socket word, and any authentication | not in the manual |

- **The default address 192.168.0.150 lies inside the ZMC subnet** (the ZMC is at `192.168.0.11`, `CLAUDE.md`; the machine PC has an address on that subnet, `head-plc/tools/plc_probe.py`
  `MACHINE_ADDRESSES`). Networking is set by the owner, never by software.
- **To serve Modbus TCP an option word must be written** (sockets 0 to 3 ship closed) and a local port set. For a TCP-server Modbus slave on socket 0 the bit layout gives `H0003`
  (open, type 0, mode 3); that value is INFERRED from the layout and is a question to the seller (`docs/HEAD-PLC.md` question 36). When it takes effect, and on which port, are not stated.
- These facts **supersede** the V8.8 reference tree's defaults (IP 192.168.1.88, port 5000, holding address 4096 + n) for this unit, as the working assumption; V8.8 stays recorded as a different
  lineage (25.12).

### 25.9 I/O electrical facts, connectors and the diagram's sketches

| Item | What the documents say | Not stated | Label |
|---|---|---|---|
| Pulse and direction headers | 16 four-pin plugs. The driver sketch shows a driver block labelled `DIR+ DIR- PUL- PUL+` wired straight to a four-position block that reads, left to right, `+`, `Y(dir)`, `Y(pulse)`, `+` (`crop_pulse_headers_pairs.png`; the first block reads `+ Y20 Y0 +`). Factory text beside it: "high-speed differential port outputs pulse plus direction, **do not connect 24 V**" (diagram; photo callout; 高速差分口输出脉冲加方向，请不要接入24V) | The physical pin order and orientation on the board's plug, the signal level, the drive current, minimum pulse width, direction set-up time, and whether the two `+` pins are a driven complement or a fixed rail. The sketch is a drawing, not a pinout | DOC |
| External drivers | The board has no stepper drivers; sixteen external drivers with differential pulse and direction inputs are still needed | which drivers; whether the old ones fit | DOC (the board), owner side (the drivers) |
| General outputs | Y40 to Y77 on the diagram (32), Y40 to Y75 on the silk (30). NPN open collector, "24V3A" (NPN集电极开路输出，电流24V3A输出，直接驱动电磁阀). The valve sketch puts the coil between +24 V and the output, with C0 and C1 on the 0 V line (`crop_outputs_power.png`). The diagram's C0 (before Y40) and C1 (after Y57) sit where the owner's photo shows G0 and G1 (position match, INFERRED) | whether 3 A is per point, per group or in total; flyback and short-circuit protection; whether C0 and C1 are joined to each other or to 0 V inside | DOC; CHAT says NPN |
| Inputs | X00 to X57 (48), one COM terminal at the left of the input row (labelled COM0) with no other COM drawn. The sketch draws COM and the two example switches on one bus labelled 0V. CHAT: "NPN input output" (NPN输入输出) | which of COM-to-0V or COM-to-24V makes an input read ON, the input voltage and threshold, the filter time and whether it can be changed, whether all 48 share the one COM. The sketch does not show the current direction, so **no sensor is wired from it** | DOC; CHAT |
| Fast inputs | High-speed counter inputs are 200 kHz (p.25); ZRN fast DOG inputs are X0, X1, X4, X5 (pp.44, 45) | the mapping on this board | DOC (manual, generic) |
| Power | Terminals `0V`, `24V`, `24V` beside the Y70 to Y77 block; the diagram's inset shows 0 V and +24 V wired to them, and the same rails feed the valve coils | supply range, current, isolation, fuse, capacitor ratings | DOC |
| RUN/STOP switch | A slide switch on the board (diagram, photo callout) | what the outputs do when it moves; whether a stored program starts at power-up with it at RUN | DOC |
| USB-A | Labelled "U-disk download port" (U盘下载口) in the photo; the diagram says it supports USB program download. CHAT: "the U-disk has U-disk generating software". The manual does not describe it | file system, file name, program format; the generating software (seller-supplied, unvetted) | DOC; CHAT |
| COM0 mini-DIN | Programming port. The diagram labels it "422" with `TX+ TX- RX+ RX-` lines; the manual says a commercial original FX download cable is enough (p.12) and gives no part number; its p.71 pin table is hand-edited | the pin positions, which type the p.71 text (RS232) or the labels (RS422) is right about | DOC |
| RS485 | Two channels: 485-1 on screw terminals `B1`, `A1`, format set by `D8120`; 485-2 on `B2`, `A2` beside CAN `H`, `L`, format set by `D8400` (diagram; photo callouts "485口1" and "485口2，CAN口"). Settings pp.76 to 81 | the third screw of a terminal block (p.72) | DOC |
| CAN | One CAN bus at 1 Mbit (diagram). The manual's preface (p.1) lists "CANOPEN protocol" among the supported protocols (DOC, read clearly), but the CAN chapter (pp.114 to 117) describes only a proprietary master/slave register-sharing network configured through `D8150` to `D8157` and `M8150`, with no CANopen content, no free-protocol or frame definition, no identifiers and no pin-out. The model tables of pp.7 and 9 carry a hidden text line "supports CANopen" under an overlay (a hint only, not shown by the page) | The **actual CAN protocol** the board speaks and whether a generic CAN node can join: UNKNOWN. The preface claim and the chapter do not agree, and the diagram's model name carries the word `CANOPEN` | DOC; the protocol UNKNOWN |
| Other | IO expansion header, AD-IN `A0` `A1` `0V` `5V` (`D8030`, `D8031`), DA-OUT `D0` `D1` `0V` (`D8080`, `D8081`), thermocouple terminals `G T1 G T2` | not used by the head design; not examined further | DOC |

### 25.10 Memory, retention and the password

- **Program and data memory.** Flash, no battery (p.1). The manual says programs up to 32k steps (p.1, p.9); the diagram says 64,000 steps; retentive capacity is 16k words (p.1) against 65,000 (pp.6, 7, 9).
- **Retention.** The diagram: power-off memory `D200` to `D7999`, "software-settable" (断电记忆D200至D7999(可软件设定)), and `R0` to `R32767` listed as supported registers (the diagram line does not say retained).
  The manual's device tables (pp.12 to 18; the F3U48 table is an overlay on a copy of the F3U32 table): `D200` to `D511` and `D512` to `D7999` retentive, `D8000` to `D8511` retentive, `R0` to `R32767` retentive on the 32- and 48-point tables,
  and `D0` to `D199`, `M0` to `M499`, `M500` to `M1023`, the counters and the S ranges marked "supports retention" (支持掉电保持), which is **ambiguous** (configurable or kept). A red note under the D rows says only "can be set from the host computer"
  (可通过上位机设置). **When data is written to Flash, how a power loss is handled and the write endurance are not stated** (CHAT: "memory chip", 内存芯片, is not an answer). Whether the Ethernet registers `R30100` and up are retained is not stated.
- **Design rule for the kit:** no retentive register is written cyclically until the bench shows which ranges are retentive and how they are written. `D0` to `D199` and `M0` to `M499` are not known to be safe either.
- **Password (p.11; CHAT about 05:27 UTC).** The manual's keyword table (rows: a protection that cannot be released, an 8-digit keyword, an 8-digit "super password", a 16-digit keyword) says that once a keyword is set,
  reading the program is restricted; for the first and third rows the only release is clearing the memory, and the 16-digit row "cannot be cracked without the keyword". CHAT: no password is set at the factory, the programmer sets it, after setting it
  the PLC memory must be cleared and the program written again, and the super encryption cannot be cracked. **Rule: never set a keyword on this board.** The manual (p.11) and the diagram each print a fixed super-password string; it is **not written anywhere in this
  repository**. The manual does not say how a keyword is set, how to see whether one is set on a new unit, whether a memory clear also removes the network settings, or whether Ethernet and Modbus access is covered.
- **Watchdog and scan time.** `WDT` is only in the instruction list (p.20). CHAT: "scan cycle is 10 ns" (扫描周期是10ns), which is the manual's basic instruction speed (p.9, an overlay cell), not a scan time and not an answer about a watchdog.

### 25.11 What stays UNKNOWN (no source gives it)

1. The **physical pin order and orientation** of each pulse header and the **differential level** (only the label order `DIR+ DIR- PUL- PUL+`, the `+ Y Y +` sketch and "no 24 V").
2. The **output state** at power-up, STOP, program error, watchdog, power loss and cable loss: the manual is silent; the chat's "same as Mitsubishi" (跟三菱一样) is a claim in a chat that names no state, which the lead read as "outputs OFF and pulses stop" (a reading, withdrawn as a working expectation on 2026-11-02, later again, §25.14), and the parts of the question about an all-outputs-disabled flag and the time to the first scan got no answer.
3. **Watchdog and scan time** ("10 ns" is not one).
4. **Retentive write timing and endurance**, and which ranges are truly retentive.
5. The **PLSY and PLSR operands**.
6. The **layout of channels Y10 to Y17** (INFERRED only), and that the instructions accept those outputs.
7. Whether **16 axes run together at rate**, and any total or CPU-load limit.
8. **What burned the old head board** (§23; nothing in these documents touches it).
9. Whether any **physical input feeds the limit flags**; the **Modbus TCP port** and how it is enabled; what the **programming-port protocol** permits over Ethernet; when a new IP or socket word takes effect and how a board is recovered.
10. Whether a **keyword is already set** on the unit, and what a memory clear removes.
11. The **maker's name**, the MCU, the firmware version and date; the **supply range**, isolation and fuse; the per-point and per-group output current; the input wiring and filter; the COM0 pin positions; the USB-A file format.
12. The **ZRN mode digit and offset** for Y10 to Y17, and the **change-during-run** and **interrupt** flags for them.
13. The **actual CAN protocol** (the preface says CANopen, the CAN chapter describes only a proprietary register-sharing network), and whether a generic CAN node can join.
14. Whether `M8438` and `D8438` (COM2 error flag and code, against the Y6 block's driving flag and acceleration word) and `D8410` to `D8419` (against the Y4 block) are what the manual or the factory table says.

### 25.12 How §24 (V8.8) relates now

- **V8.8 stays recorded as a different lineage, labelled V8.8 only.** Its verdicts (the image and pin map are REFUTED as this board's; whether the clone derives from that family is UNKNOWN, leaning no) are **untouched**: the manual names no MCU except in
  an overlay-edited model-table cell, so these documents neither support nor refute a derivation, and the seller's answers to questions 16 and 17 are still not received.
- **Where DOC and V8.8 disagree for this unit, the DOC value is the working assumption, untested:** default IP 192.168.0.150 (not 192.168.1.88); Modbus TCP off at the factory with its port not stated (not on port 5000); `D n` at holding address `n` per the serial table of p.83 (not 4096 + n); `D200` to `D7999` the retentive class (not `D200` to `D600`);
  Ethernet servicing once per scan with 8 sockets, programming-port sockets open by default (V8.8: Ethernet off until `D7000` is set). The `D7000` block, the exception-length quirk and the V8.8 STOP table do not apply to this unit as documented, and are family tests only if the family question is ever asked again.
- **§24.4's reading of port 5551 is superseded for this unit:** an open 5551 is now the documented default (socket 5, programming-port protocol), not a hint of an MC 1E port. §24.4 steps 5 and 6 and the `discover` port list are revisited in `docs/HEAD-PLC.md` §10.
- **§23.2 Block 2 and §23.3** (the headers' "about 4 pins each", the unknown pulse and direction points, Ethernet defaults, retention) are partly superseded: the pairing, the four labels per plug, the Ethernet defaults and the retention classes are now DOC. Pin order, level, output state and write behaviour are still UNKNOWN (25.11).
- The V8.8 hazards of §24.3 (floating pins behind a boot delay, a brown-out save that clears Y, a download hold) remain **questions to measure** on this board; the DOC says nothing about any of them.

### 25.13 Gates, residuals, and what this section does not do

**Gates.** No gate from G0 to G8 closes, and none is advanced to passed by DOC or CHAT evidence (`docs/HEAD-PLC.md` §1.3 has one row per gate). G0 and G1 are untouched. G2 has a documented claim to confirm and no measurement. G3 has one chat claim and no number. G4 has per-channel
registers and a ceiling to test. G5 has a documented socket model. G6 has named hazards (M8029 on abort, BUSY not meaning stopped, retentive writes). G7's second half is the owner's undecided arrangement. G8 is unchanged.

**Residuals, restated, not softened.** The E-stop is single-channel and needs a person; there is no external device monitoring and no guard interlock; no controller or drive enforces a travel limit, the soft limits live only in the server and the PLC's limit flags
are program bits; `UnverifiedRotationFeedback` is active (`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`) and concerns the R axes whose motors were just swapped; Y1/Y2 racking is undetected; the vendor boards acknowledge nothing, and for the head leg that note is
rewritten only after a bench proof; Z is open loop and a Z height is a belief. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN. The head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded;
output state at STOP is unknown; the burn cause is unknown; a stop must reach three controllers over three links, and the arm gate and admission check are per command, not per link. The hold-or-drop decision and the stop and E-stop arrangement for the head are open owner decisions. The PLC is an uncertified
device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated as documented. The full list is in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later entry). **No safety function is claimed anywhere in this section.**

⚠ **Not done by this section.** As first written, this section changed no code, test, tool, `head-plc/regmap.json` or layout id (0x0195, 405), wrote no `MigrationGap` row, did not fill `head-plc/ladder/axis_pins.json`, and no packet was sent. Nothing was run in GX Works2 or on the PLC. The PLC is
still in its box.

**Written afterwards (same branch, same day).** `head-plc/ladder/axis_pins.json` was **partly filled** from this section's DOC evidence (pulse output, direction output and busy flag of all 16 axes; the Y10 to Y17 busy flags are INFERRED in position and DOC in block address; the axis-to-header assignment is a PROPOSAL). `family`, `start_timeout_ms`, `ramp_reg_unit`, every `dir_positive_on` and every `ramp_reg` stay **null** (bench facts), so `gen_axis_blocks.py` still refuses with exit 2 and lists 18 values. `head-plc/ladder/test_gen_axis_blocks.py` was extended with it (a renamed test and the new class `TestShippedPinTable`), and `head-plc/bench/BENCH-FA.md` and `head-plc/bench/RESULTS-FA.md` gained the Persian cards T15 to T17 and their result rows, with T0 to T14 updated. `regmap.json`, the layout id 0x0195 (405), the host link and `head_v0.il.txt` are unchanged. Nothing is MEASURED, no gate passes, nothing was run on a PLC, and no packet was sent. Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later entry, last paragraph) first.

### 25.14 An unattributed text of about 10:18 UTC: header, output states and Modbus (added 2026-11-02, later again)

The owner pasted a long Persian text, without saying who wrote it, apparently in reply to the three priority questions of `/mnt/project-files/head-board-burn/manufacturer-questions-batch2-zh-fa.md` (header pin order and level, output states, Modbus TCP). It is labelled **UNATTRIBUTED**: not CHAT (nothing says it came from the seller shop's chat) and not DOC (it is not a maker's document). It may have been written by a person or by a tool; the text does not say. Its wording is generic ("usually", "the common standard", "check the silkscreen", an analogy to a driver chip), and it cites the manual's own section 8.2 and pp.110 and 111 (in this PDF there are two sections numbered 8.2; the option-word table is on p.109 and pp.110 and 111 hold the socket instructions), so it adds nothing a reader of the manual and of general PLC practice could not write. **Nothing in it is MEASURED.** Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later again) first. If the owner says the seller wrote it, the label becomes CHAT and every comparison below stands.

| Item | What the text says | Compared with the documents | Status |
|---|---|---|---|
| Header output type | 5 V differential line driver, "like an AM26C31" | The documents say "high-speed differential port ... do not connect 24 V" (§25.9) and give no voltage or chip | UNATTRIBUTED; chip class only |
| Header levels and current | high about 3.5 to 5 V, low about 0 to 0.5 V, up to about 20 mA per pin | In no document of this board | UNATTRIBUTED; bench T4 |
| Header pin order | pin 1 `PUL+`, 2 `PUL-`, 3 `DIR+`, 4 `DIR-`; "check the silkscreen" | The sketch reads `+ Y(dir) Y(pulse) +` (both outer pins `+`) with labels `DIR+ DIR- PUL- PUL+`. Read from one end that is `DIR+ DIR- PUL- PUL+`, from the other `PUL+ PUL- DIR- DIR+`. **The text matches neither**: it equals the second reading on the pulse pair (pins 1 and 2) with the direction pair exchanged, and puts `DIR-` on an outer pin. No notch orientation, no numbering rule | UNKNOWN stays; conflicts with the DOC sketch |
| Before the first scan | all OFF (pulse, direction, general); no duration | The manual is silent | UNATTRIBUTED |
| RUN/STOP switch to STOP | pulses OFF at once; direction "hold or OFF"; general "hold" | The manual is silent about the PLC's own STOP. "Hold or OFF" is not an answer | UNATTRIBUTED; contradicts the lead's OFF reading of "same as Mitsubishi" for `Y40` and up |
| Stop by a communication command | all outputs "hold" | The text does not say what the command stops. If it leaves the PLC in STOP, this conflicts with the row above | UNATTRIBUTED; possibly inconsistent with the row above |
| Program error, watchdog reset | all OFF | The manual is silent; a hardware watchdog is not described | UNATTRIBUTED |
| Power loss | "floating or OFF" | Not an answer | UNATTRIBUTED |
| Ethernet cable removed | all "hold", unless a network monitoring timer is defined | Not in the manual, which lists `R30107` (communication timeout 2000 ms) and `R30108` (retries 3) without saying what they govern (§25.8). If true, no PLC reaction to losing the host is documented; a heartbeat or acknowledgement timeout in the ladder (G6) would react | UNATTRIBUTED |
| Pulse train when the PLC goes to STOP | stops at once ("the hardware stops pulsing") | The manual's stops are instruction stops (decelerated with ramps, immediate without; ZRN stops from creep without deceleration; §25.7); nothing says what a running train does at the PLC's STOP | UNATTRIBUTED |
| Modbus TCP port | 502, "the standard port" | The manual puts socket 0's local port in `R30123`, default 0 (p.109), so the port is whatever is written there; 502 is a convention, not a documented default. The text gives 502 as the standard Modbus TCP port, not as this board's | UNATTRIBUTED; UNKNOWN as a fact about this board |
| Modbus station number | "usually 1" | No register table of the manual gives the board's Modbus slave station number (the stations in IVRD, IVWR, IVMC and ADPRW operands are the board as master; `D8150` is the CAN station number) | UNATTRIBUTED; UNKNOWN |
| `H0003` in `R30115` | "per the manual's table, if the protocol is enabled through the bits" | `R30115` bit 15 = 0 open, bits 14 to 8 type (0 TCP server), bits 7 to 0 mode (3 Modbus TCP slave): `H0003` is that table's composition, worked out here from the DOC table, not anyone's statement about the board | INFERRED from the DOC bit layout (as in §25.8); its effect untested |
| When a socket word takes effect | "usually applied fully and stably after a power cycle or a hardware reset" | Not stated | UNATTRIBUTED; UNKNOWN |

**Effect on §25.11.** Items 1 (pin order and level), 2 (output state) and 9 (the Modbus TCP port and how it is enabled) stay UNKNOWN. No row of §25.2 to §25.10 changes. The one change of reading: the lead's reading of "same as Mitsubishi" as "outputs OFF and pulses stop" (item 2 above) is withdrawn as a working expectation, because this text says the general outputs hold at STOP; the bench card T3 carries both as values to confirm or refute (`head-plc/bench/BENCH-FA.md`). If the general outputs do hold at STOP, a stopped PLC leaves the vacuum valves and any output wired as a driver enable as they were. A held vacuum valve is the open hold-or-drop decision of the owner; a held output wired as a driver enable keeps a driver energised with no pulses, which is not a safe state.

**Residuals, restated, not softened.** This subsection changes none of them. The full list, in full, is the "Residuals, restated, not softened" paragraph of §25.13 above and the residuals section of the `docs/SAFETY-RESIDUALS.md` entry of 2026-11-02, later again (heading at line 5209). **No safety function is claimed. No gate closes. The PLC stays NO-GO until G0 to G8 pass.**

⚠ **Not done by this subsection.** No code, test, tool, `regmap.json`, layout id or `axis_pins.json` changed; no packet was sent; nothing was run on the PLC, which is in its box.

Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later again, heading at line 5209; the earlier 2026-11-02 evidence entry is at line 5141) first, per `CLAUDE.md`.

### 25.15 A best-estimate bench build of the whole head program (added 2026-11-02, later still): every gap of the pin table filled with the closest estimate, in a separate file, nothing MEASURED

**Why it exists.** At 10:51 and 10:55 UTC the owner asked for the program to be written in full, each unknown at what is thought closest to reality, so that the bench tests show which estimates hold. The canonical pin table `head-plc/ladder/axis_pins.json` keeps every bench fact null (35 fields: the family, the start timeout, the ramp unit, 16 direction polarities and 16 ramp registers) and the generator still refuses it, listing 18 of them (corrected 2026-11-02, review: this sentence first said "keeps its 18 bench facts null"; 18 is the length of the refusal list, which leaves out the ramp fields while the family is null). The estimates live in a **separate** file, `head-plc/ladder/axis_pins.guess.json`, which `gen_axis_blocks.py --guess` reads to fill only what the canonical table leaves null. The output is `head-plc/ladder/head_v0.guess.il.txt` (drawing: `head_v0.guess.ladder.txt`), with every guessed value listed in a banner at the top of the file and again at the top of module B, and `.guess.` forced into the file name. (Added 2026-11-02, review: the drawing first carried neither banner; it now carries the top banner, the note under it and module B's header as written in the IL, and now carries the GUESS, NOT MEASURED note on the rung with the four `CAP_*` lines. That rung's title, "0 = not measured: ARM is refused while any is 0", was false for this build and was the only note the rung had; the drawing now says under it that ARM is possible with the guessed ceilings and that the title describes `head_v0.il.txt`, where all four are 0.) **It is a build for the bench, not a program for the head**: fitting stays NO-GO until G0 to G8 pass (§25.13). Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later still) first.

**Each estimate against the evidence of this section.**

| Estimate | Value in the build | Evidence it rests on | Label | What would make it wrong | Bench test |
|---|---|---|---|---|---|
| Instruction family | `DDRVI` (32-bit relative positioning) | DRVI's operands are described (§25.6: count, frequency, pulse output, direction output) and it ramps from the channel's time words (§25.3). PLSY's operands are not described, and PLSY has no ramp | GUESS | DRVI not accepting Y10 to Y17 (the footnotes stop at Y007, §25.4); a ramp that ignores `+8`/`+9` | T5, T16 |
| D block per channel | `D8340` ... `D8290`, same digits as the M base | §25.2 (bases DOC for all 16) | DOC (layout of Y10 to Y17 INFERRED, §25.3) | a Y10 to Y17 block with another layout | T15 |
| Ramp words | `+8` and `+9`, both written with the same time | §25.3 (factory: `+8` acceleration, `+9` deceleration) and §25.4 (manual tables swap them) | DOC | a word width other than 16 bits, or a unit other than ms | T15 |
| Ramp unit | ms | §25.3 (printed on the factory table) | DOC | as above | T15 |
| Ramp time range | 50 to 5,000 ms | No document of this board prints a range. The value is the original FX3U's range as the author remembers it. The EXTR notes (pp.61 to 67) say a time or speed outside the setting range gives a position control error at start; that DRVI behaves the same is INFERRED | GUESS | a wider or narrower range (the move would be refused needlessly, or start and fault on the board) | T15 (write 49, 50, 5,000 and 5,001) |
| Speed operand | 10 to 200,000 Hz | §25.5 (DRVI operand, 32-bit) | DOC | none in the documents; whether every channel reaches it is a separate question (§25.5, T6) | T5 |
| Count operand | ±999,999, 0 excluded | the maker's manual pp.51 to 54 (DRVI count operand, 32-bit), as cited by `head-plc/ladder/axis_pins.guess.json`; §25.6 lists the operand without its range, and no row of this section records the range (corrected 2026-11-02, review: this cell first cited §25.6; the manual is not in this repository and the pages were not re-read for the correction) | DOC (as labelled in the guess file) | none in the documents | T5 |
| Maximum-speed and base-speed words | maximum := the move's own speed, base := 0 | §25.3 (`+3`/`+4` maximum, 32-bit by the merged cells; `+2` base) | DOC for the words, PROPOSAL for the values | a maximum below the move's speed clipping the move, or a word the pulse engine does not read | T15 |
| Ramp enable | `M8338` held ON every scan | §25.3 (one flag for all channels) and §25.7 (OFF means a frequency change with no ramp, described for PLSV) | DOC meaning, GUESS that DRVI uses it | DRVI ramping only with it OFF (unlikely; the manual describes OFF as "no ramp") | T15 |
| Abort | drive contact OFF, then the block's `+9` flag | §25.3 (`+9` labelled "pulse stop command", no description) and §25.7 (contact OFF gives a decelerated stop and no `M8029`) | DOC label, GUESS meaning | the flag meaning something else on this clone; the stop being decelerated anyway | T15 step 3, T8-09, T8-11, T15-16, T15-17 |
| Start timeout | 200 ms from the request to the busy flag | none for this board; a scan of 5 to 20 ms is plausible for about 11,700 steps (INFERRED from the FX step formula; about 11,600 before the reason-4 rungs, corrected 2026-11-02, review) | GUESS | a scan above about 20 ms, or a busy flag that rises late | T2, T18-08, T5 |
| Direction polarity | ON = positive, all 16 | DDRVI drives the direction output itself; ON for a positive count is the original FX3U's convention | INFERRED | the opposite level on this clone (which way a nozzle moves is set at commissioning in any case) | T16-13 |
| The four ceilings | Z and R: 200,000 pulses/s, 4,000,000 pulses/s² | pulse-engine limits: the 200,000 Hz operand (§25.5) and 1000 x 200,000 / 50 ms | GUESS | they are not mechanical limits and are never used as such | T5 to T7 |

**How the ramp question was removed rather than guessed.** Two things the documents leave open would each change the realised ramp: which of `+8` and `+9` is acceleration (§25.4), and whether a ramp time spans base speed to the maximum-speed register or base speed to the move's own speed (neither the manual nor the factory table says). The build writes the **same** time to both words, and sets the maximum-speed register to the move's own speed with base 0, so both readings of each question give the same ramp. The time is `ceil(1000 x SPEED / ACCEL)` ms, rounded up so that the realised acceleration is never above the request. A move whose time falls outside the guessed range, or whose speed or count falls outside the DOC operand ranges, is **refused** by the PLC as a PULSE_ENGINE fault with a reason code, never clipped or split (`head-plc/INTERFACE.md` §7.2). (Note of 2026-11-02, review: the speed range is recorded in §25.5; the count range is DOC only as the guess file labels it, citing the manual's pp.51 to 54, see the table above.)

**What the build adds to the hazards of §25.4 and §25.7.**

- **COM2 collisions.** Each move writes `+2`, `+3`/`+4`, `+8` and `+9` of the channel block. For Y4 that is `D8412` to `D8414`, `D8418` and `D8419`, ~~all inside the RS2 channel-2 range of §25.4~~ all inside rule R8's span (corrected 2026-11-02, review: only `D8412` to `D8414` lie in the RS2 channel-2 range `D8410` to `D8416`; §25.4 lists `D8419` with its scope unstated and does not name `D8418`); for Y6 it is `D8432` to `D8434`, `D8438` (the manual's COM2 error code) and `D8439` (not named by §25.4). No COM2 setting and no RS or RS2 instruction is used. The build reads back every word it wrote in the same scan and refuses the move if one did not keep its value; that cannot show a word that kept the value but is not the one the pulse engine reads. T15 reads the Y4 and Y6 blocks first for this reason.
- **Rule R8 against those writes (added 2026-11-02, review).** Rule R8 (`docs/HEAD-PLC.md` §6.1) allows no COM2 setting until the bench shows what `D8410` to `D8419`, `M8438` and `D8438` hold, so those words are treated as read-only, yet a move of axis 4 writes `D8412`, `D8413` (32-bit, so `D8414` too), `D8418` and `D8419`, and a move of axis 6 writes `D8438` inside that span (its other writes, `D8432` to `D8434` and `D8439`, lie outside it). Until hamed resolves the collision (T15-14) and changes R8, no move on axis 4 or 6 goes through this build: the bench driver `head-plc/tools/plc_bench.py` refuses MOVE_REL, MOVE_ABS and the T18 card on those axes, with no override, and still reads their status. The build itself does not refuse such a move.
- **`M8029` is not used.** §25.7 says it does not operate on an abort. The build uses the busy flag and the start timeout only.
- **Same output, BUSY ON (corrected 2026-11-02, review).** §25.7 says no positioning instruction naming the output can run while its busy flag is ON. This bullet first said "Module A already refuses a move to a busy axis; the build adds nothing here", and that missed a case. Module A refuses a move while the axis's contract BUSY bit is ON, but an abort clears that bit at once, while the drive contact going OFF gives a decelerated stop (§25.7), so the channel's busy flag can still be ON when the next request of that axis arrives. As first generated, the build could then latch that old busy flag as the new move's start and report the old train's end as FIN. The build now refuses a request whose channel busy flag is already ON in the request scan (reason 4 in `D1100+a`, a PULSE_ENGINE fault, the same path as an out-of-range move), and the pulse-seen latch is never set in the request scan (`head-plc/INTERFACE.md` §7.2). That is the build's behaviour, not a measurement: how long a channel stays busy after an abort is a T8 and T15 question.
- **The abort's `+9` flag is released before the next move** of that channel (in the same rung that writes the ramp words). If the clone latches that flag differently, a channel could stay stopped: T8 checks that the next move after an abort runs.

**What this subsection does not change.** No row of §25.2 to §25.14 changes and no label is raised. §25.11 (what stays UNKNOWN) stands in full: an estimate fills a field in a bench build, it does not answer the question. The canonical `head_v0.il.txt` keeps its ceilings at 0 and so keeps ARM refused; the guess build has non-zero ceilings and so allows ARM, which on the bench with nothing connected drives test loads only. `regmap.json`, the layout id (0x0195, 405) and the host code are unchanged.

**Residuals, restated, not softened.** This subsection changes none of them; the full list is the "Residuals, restated, not softened" paragraph of §25.13 and the residuals section of the `docs/SAFETY-RESIDUALS.md` entry of 2026-11-02, later still. **No safety function is claimed. No gate closes. The PLC stays NO-GO until G0 to G8 pass.**

⚠ **Not run, not fitted.** The build ran only on the repository's Python model of the ladder with a Python stand-in for the pulse engine, written by the same author. It was not compiled in GX Works2 and not loaded on any PLC. No packet was sent; the PLC is in its box.

Logged in `docs/SAFETY-RESIDUALS.md` (2026-11-02, later still, heading at line 5252) first, per `CLAUDE.md`.
The corrections marked "2026-11-02, review" in this subsection are logged in the `docs/SAFETY-RESIDUALS.md` entry headed "2026-11-02 (review, software only, nothing fitted)". They change no label upward, pass no gate and add no safety function.
Working document: [`docs/HEAD-PLC.md`](HEAD-PLC.md).
