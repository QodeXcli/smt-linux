# Motion controller selection — 2026-09-20

Why this project is **not** replacing the vendor control boards wholesale, what shape a
replacement should take if it ever happens, and how a candidate is judged.

Written because the owner, after three days of chasing a servo fault, proposed replacing the
controller and rebuilding the system properly. That is a legitimate instinct with real
evidence behind it, and it is also — today — the wrong move for reasons that were worth
writing down rather than re-deriving the next time the machine is frustrating.

---

## ⛔ The premise that prompted it was wrong, and the machine said so

The owner's read was *"the controller board isn't sending the right request."* Two facts
from the same week contradict it:

1. **The `X` drive raises `Er-4` with `CN1` physically disconnected** (`HARDWARE-FINDINGS.md`
   §3f). A cable that is not attached cannot be the cause of the fault behind it.
2. **Both `Y` axes respond to that same board.** The 2026-09-19 video shows both `Y` drives
   reading a live, jittering `r 190` / `r -190` under a home command.

A board that could not emit a valid command would not drive two axes correctly and fail only
on the third. The fault is one drive, and the manufacturer's own alarm table calls for
replacing it.

⚠ This entry exists partly as a guard: exhaustion makes a big rewrite feel like relief. The
cheap fix was a single part.

---

## ⚠⚠ "Replace the controller" is not a motion-controller swap

The gantry board is not a motion card. It is the machine's I/O concentrator:

| gantry board (`192.168.1.116:1000`) | head board (`192.168.2.116:2000`) |
|---|---|
| `X` and `Y` motion | 12 `Z` lifts |
| **12 feeder slots** (7 with migrated coordinates) | 12 nozzle rotations |
| feeder pneumatics | **24 valve outputs** (12 vacuum + 12 blow) |
| conveyor, clamp, rail width | purge |
| vacuum pump | |
| both camera LEDs | |

Replacing it means re-engineering the feeders, conveyor, clamp, rail width, vacuum pump, and
— on the other board — 24 valves and 24 head axes. Months, not a purchase.

**And the part being replaced is the part that works.** Feeders, conveyor, vacuum and nozzles
all function. What is weak is *motion*: `FIRMWARE-FINDINGS.md` Finding 3 (pulse edges toggled
in software inside a timer ISR) and Finding 6 (no encoder returns to the MCU).

---

## ✓ The shape that does make sense: split by what works

> A separate motion controller for **`X` / `Y1` / `Y2` only**, with the existing boards left
> in place doing feeders, conveyor, valves, pump and nozzles.

This is a fraction of the work, touches none of the 12 feeders or 24 valves, and it fulfils
the architecture `CLAUDE.md` already specified (line 134): *"a streamed trajectory buffer
(Grbl/LinuxCNC-style: host sends checkpoints ahead of time, firmware interpolates between
them locally)."* A real motion controller does exactly that.

⚠ **It adds a third endpoint, and therefore a third place a stop must reach.** `106r`
currently goes to both boards (`encode_soft_stop_all`). A new controller is a third device
that must be stopped, and the hardware E-stop remains the only thing that stops all of them
at once. This is a design obligation, not a detail.

---

## Selection criteria

Derived from the drives actually fitted (`PS100-40`, `CN1` read at pages 15–21) rather than
from generic advice:

| # | requirement | why, specifically |
|---|---|---|
| 1 | **≥ 4 pulse axes** | 3 needed (`X`,`Y1`,`Y2`); a 4th leaves room for the rail-width motor |
| 2 | ⚠⚠ **differential 5 V outputs** | the drive's `PULS`/`SIGN` inputs are **damaged above 5 V** (§4.4.3), and differential raises the ceiling from 200 to **500 kpps** |
| 3 | **≥ 500 kpps** | 200 kpps is needed at the `400 pulses/mm` that §3c argues for |
| 4 | ⚠⚠ **Linux SDK (a real `.so`)** | this is `smt-linux`; the host is Rust on Linux. A Windows-only DLL is a dead end regardless of hardware quality |
| 5 | **documented Ethernet protocol** | see the rule below |
| 6 | **gantry / master-slave axis pairing** | the only practical protection for `Y1`+`Y2`; `SAFETY-RESIDUALS.md` records that nothing detects racking |
| 7 | limit, home and **index** inputs | `OZ+`/`OZ−` from each drive can feed a precise home index |
| 8 | *(nice)* `RS485` master | the drives speak Modbus on `CN1` — a path to reading alarm codes without photographing a display |

### ⚠⚠ The rule that outranks the spec sheet: **no manual, no purchase**

This project's three most expensive mistakes were all undocumented model suffixes:

| what | cost |
|---|---|
| `ASD-A2-0421-`**`F`** — `-F` is DMCNET, no pulse input at all | a whole set of drives, unusable |
| `PS100-40`**`N`** — the manual's own rule says `N` is "customer-customised", not an interface code | a withdrawn inference, recorded in §3f |
| the vendor STM32 boards | the protocol had to be **decompiled out of the vendor application** |
| the `PS100` manual being unfindable | days stuck on `Er-4` until the owner supplied the PDF |

Buying an undocumented controller repeats precisely the failure this project exists to
escape — and worse, because the vendor at least got its own boards running. A controller
bought with no manual is one that must be brought up from zero, alone.

---

## Candidates evaluated

### ✓ Zmotion (正运动) `ZMC304X` / `ZMC304L` — **recommended**

⚠⚠ **Corrected 2026-09-20, later the same day.** The paragraph below was written believing
the board photograph showed the `304L`. The owner corrected it: **that photograph was the
`304X`**, and the `304L` is a *different, reduced* board. A second photograph settles the
differences, which are recorded in their own subsection after this one. The `304X` assessment
here stands as written — it was always an assessment of the `304X` — but the sentence that
treated it as evidence about the `304L` was wrong and is struck there.

Assessed against a photograph of the actual `ZMC304X` board (owner, 2026-09-20). Every
countable feature matches the documented `ZMC304X` specification:

| observed on the board | documented spec |
|---|---|
| `IN0`–`IN23` = 24 inputs | 24 ✓ |
| `OUT0`–`OUT11` = 12 outputs | 12 ✓ |
| `ETHERNET` RJ45, `RS232` DB9, `485A/B`, `422TX±/RX±`, `CANL/H`, `UDISK` | ✓ |
| `DA0/DA1/AD0/AD1` analog | ✓ |
| `E+24V` / `EGND` / `FG` | 24 V DC, 10 W ✓ |
| `Axis0`–`Axis3`, each on its own **HD26** connector | 4 axes ✓ |

- ✓ **Pulse: 10 MHz per axis**, pulse+direction or dual-pulse — 20× the requirement
- ✓ **Differential 5 V**, powered from the controller's own supply (the `E5V` terminal)
- ✓ **Linux**: `libzmotion.so` with `zmcaux.cpp` / `zmotion.h` / `zmcaux.h`; the vendor
  publishes an "Open Linux Platform" guide. FFI-able from Rust exactly as this project
  already binds Hikvision MVS and Halcon
- ✓ Electronic gear, synchronous following, cam, virtual axis — the `Y1`+`Y2` pairing
- ✓ Linear / circular / helical / spline interpolation on the controller itself
- ✓ Encoder inputs on all axes (unusable with these drives — see below — but future-proof)

⚠ **A per-axis `HD26` connector means four mating plugs are needed**, and salvage sellers
often ship the unit alone. Ask.

⚠ **`ZMC304L` is not in any Zmotion documentation found**; only `ZMC304`, `ZMC304X`,
`ZMC306X`, `ZMC303`, `ZMC308BE` are. ~~The board photograph matching the `ZMC304X` spec
exactly is the evidence relied on here.~~ ⚠ **That sentence was wrong** — the photograph was
of the `304X`. What is known about the `304L` is in the subsection below, from its own
photograph. Salvage sellers (`拆机回收`) transcribe model numbers loosely, and the `-ZD` suffix
on the `304X` unit is likewise undocumented.

### The `304L` is a reduced variant, not a relabelled `304X` (photographed 2026-09-20)

Counted off a photograph of the `304L` itself:

| | `ZMC304X` | `304L` |
|---|---|---|
| inputs | `IN0`–`IN23` = 24 | `IN0`–`IN23` = **24** — same |
| outputs | `OUT0`–`OUT11` = **12** | `OUT0`–`OUT7` = **8** |
| **axis connectors** | 4× **`HD26`** (26 pin) | 4× **`HD15`** (15 pin, VGA shell) |
| analog | `DA0`/`DA1`/`AD0`/`AD1` | same |
| Ethernet, `RS232`, `485`, `422`, `CAN`, `UDISK` | all | **all** — same |

**Neither reduction bites for this machine.**

- **8 outputs instead of 12** — this controller is wanted for *motion only*; feeders, valves
  and the pump stay on the existing boards. Outputs would carry at most enable and
  alarm-reset per drive.
- **`HD15` instead of `HD26`** — 15 pins is exactly enough for a full differential axis:
  `PUL±` (2) + `DIR±` (2) + `EA±`/`EB±`/`EZ±` (6) + `5V`/`GND` (2) + `ALM`/`CLR` (2) = 14.
  ⚠ Inferred from pin count, **not read from a pinout** — see the open question below.
  ✓ And it is a practical *advantage* here: `HD15` is the VGA shell, available anywhere,
  where `HD26` is a specialty part. The "four mating plugs needed" problem is much smaller.

⚠⚠ **The open question is unchanged and is the one that matters: is the pulse output
differential at 5 V?** The `PS100`'s `PULS`/`SIGN` inputs are damaged above 5 V (§4.4.3). The
axis pinout must be obtained before wiring, from the seller or the hardware manual. Nothing
in a photograph settles it.

⚠ The `304L` photograph also carries a sticker reading **`192.168.0.11`** — the previous
installation's IP. Evidence the unit was in service and configured, which is reassuring about
its health and makes the password-lock question more pressing, not less.

⚠ **Salvage units can be password-locked** with the previous owner's ZBasic program. Unasked
as of writing, and it is the question that decides whether a cheap unit is usable at all.

### ✓✓✓ Decision: `ZMC304X-ZD` (2026-09-20) — and the 5 V question answered

The owner chose the `ZMC304X`. Label photographed: `四轴运动控制器`, model **`ZMC304X-ZD`**,
24 V DC, 10 W, 205×134 mm, `S/N 304XZD200100360` — a second unit from the same salvage batch
as the first photograph (`…507`).

**The blocking question — is the pulse output 5 V, or 24 V that would destroy the drives? — is
now answered.** Zmotion's `AXIS` interface, from several independent Chinese technical sources
reporting the same architecture:

> 轴接口包含脉冲输出、编码器反馈、驱动器的使能和报警信号、**5V 电源输出**和公共端。
> 脉冲输出有四个端子：**`PUL+`、`PUL−`、`DIR+`、`DIR−`**。
> 编码器反馈：`EA±`、`EB±`、`EZ±`。
> 单端连接方式采用共阳极的接法，将驱动器的公共端接入 DB26 提供的 **`+5V`** 端子上。

✓ `PUL+`/`PUL−` and `DIR+`/`DIR−` are complementary pairs — a **differential line driver**.
✓ The connector supplies **+5 V** and single-ended wiring uses it as the drive's common anode,
which is only coherent for a 5 V system. A separate source puts it plainly:
*“控制器 **5V** 脉冲轴和编码器接口采用内部电源”*.
✓ Under the `PS100`'s 5 V damage threshold (§4.4.3), with margin.

⚠ **Evidence grade, stated honestly:** this comes from search summaries of Chinese technical
pages, **not from the manual PDF** — every host carrying it (`zmotion.com.cn`,
`file.zmotion.com.cn`, `zmotionglobal.com`, `manualslib.com`, `scribd.com`,
`thefrequencyinverters.com`) is blocked by this environment's egress policy, tried and
confirmed. What raises confidence above a single citation is that several independent sources
describe the same architecture, and that it is a **platform-level** design across the `ZMC`
family rather than a per-model option.

✓✓ **Corroborated by the seller, 2026-09-20.** Asked directly — *"is the axis pulse output
5 V differential (line driver) or 24 V open collector?"* — the answer was **`5V的`** ("it's
5 V"). That is a second, independent source, from someone with the unit in hand, agreeing with
the web evidence above. The evidence grade for this claim moves from *inferred from several
consistent sources* to *inferred and confirmed by the vendor*.

The same exchange settled the other three open items:

| asked | answered |
|---|---|
| pulse output 5 V or 24 V | **`5V的`** — 5 V ✓ |
| can you supply the axis pinout | `可以提供` — yes ✓ |
| are the 4 mating connectors included | `只有二手的可以提供` — used ones only ⚠ acceptable |
| is it password-locked | `没有密码，可以恢复出厂设置` — no password, factory reset available ✓ |

⚠ **A verbal answer is still not a measurement**, and the arrival check below stands — not out
of distrust, but because it costs five minutes and is definitive where a claim about a salvage
unit is not. ⚠ The `-ZD` suffix also remains undocumented. Both are settled on arrival, by the
checks below.

⚠ **If the used connectors arrive with wire pigtails** cut from the donor machine, the wire
**colours carry no meaning** — they are the previous machine's convention, not a standard.
They must be traced pin by pin, exactly as the motor power cable had to be (§3f). The seller
was asked to leave the pigtails long rather than trimmed short.

### ⚠⚠ The `-ZD` firmware does not support interpolation (seller, 2026-09-20)

Unprompted, before any money changed hands, the seller asked: 「你这个卡不要插补运动的吧」
— *"you don't need interpolated motion on this card, do you?"* — and, when pressed, stated it
plainly:

> 这款不支持的插补的，有电子凸轮。但是满足你的需求

*"This model does not support interpolation; it has electronic cam. But it meets your needs."*

**This is the fourth suffix surprise this project has paid for**, and the first one caught
*before* purchase rather than after:

| # | part | the suffix | what it cost |
|---|---|---|---|
| 1 | Delta `ASD-A2-0421-F` | `-F` = DMCNET fieldbus | three drives that **cannot accept a pulse** — see `CLAUDE.md` |
| 2 | `PS100-40N` | `N` = 客户定制, per §2.2 of its own manual | a command-interface reading inferred by analogy, then withdrawn |
| 3 | the two vendor STM32 boards | no model marking at all | the grammar had to be recovered from decompiled IL |
| 4 | `ZMC304X-**ZD**` | undocumented OEM variant | **no interpolation** — caught by an honest seller, not by us |

⚠ The standing consequence for the rest of this document: **`-ZD` is not a `ZMC304X`.** Every
specification recorded above — 10 MHz per axis, `libzmotion.so`, the `DB26` `AXIS` pinout,
even the 5 V that the seller separately confirmed — was gathered for the *standard* `ZMC304X`
and is now known to be **not transferable in general** to this variant. The 5 V answer
survives because the seller confirmed it directly for the unit in hand; nothing else has that
second source.

#### Is missing interpolation fatal? No — but for a reason worth stating precisely

Pick-and-place is **point-to-point**. A head goes from a feeder to a board coordinate; the
*path* between those two points is not a product requirement, only the endpoint is. Nothing in
this machine cuts an arc or follows a contour. `smt-planner`'s `CoordinatedMove` exists to keep
X and Y on a straight line so the move is *predictable and time-optimal*, not because a curved
path would place the part wrongly.

So a controller without interpolation can still run this machine — the host issues independent
axis moves and the parts land in the right places.

⚠ What is **not** optional, and is a different feature entirely:

**Y1/Y2 gantry synchronisation.** Two motors drive one beam. If they diverge the gantry racks,
and `docs/HARDWARE-FINDINGS.md` §3 records that **nothing on this machine detects racking** —
`docs/SAFETY-RESIDUALS.md` hardened that residual on 2026-09-20 to *unachievable with the
drives now fitted*, because `PS100` `CN1` returns only `OZ±` (Z phase, one pulse per rev). A
gantry that twists therefore twists **silently**. This is the one motion feature that cannot be
traded away.

✓ **Electronic cam and electronic gear are the right mechanism for it.** A 1:1 master/slave
relationship — Y2 following Y1 — is precisely what a gantry pair needs, and it is the feature
the seller volunteered as present. So 「有电子凸轮」 is, most likely, already the answer to the
synchronisation question rather than a consolation prize: the seller's 「满足你的需求」 was a
claim about *this* requirement.

⚠ Unverified on the unit itself. Confirmed on arrival by configuring Y2 as a 1:1 follower of Y1
and checking that a Y1 jog carries Y2 with it — before either motor is coupled to the beam.

#### What the seller's honesty is worth as evidence

The seller raised the interpolation limitation **themselves**, about a unit they were selling,
to a buyer who had not asked. A seller optimising for the sale does not do that. Their
subsequent 「哎，我都问你几遍了」 — *"I've asked you this several times already"* — reads as
frustration at an unanswered question, not evasion: they had asked twice whether interpolation
was needed and had not received a straight yes or no.

The correct response to that is to answer the question they actually asked, which is recorded
here because it is a decision: **we told them we do not need interpolation**, and we are
therefore buying a controller with a documented capability gap, knowingly, on the reasoning
above. If a future requirement needs contouring, this controller will not provide it.

### ✓✓ The seller's gantry answer: **one axis, two servos** (2026-09-20)

Asked whether the card can synchronise Y1 and Y2, the seller did not answer the question as
posed — they rejected its premise:

> `ZMC304，4`
> 龙门建议不要用两个轴，用伺服的龙门来实现，就是一个轴，两个伺服

*"ZMC304, 4 [axes]. For the gantry I suggest not using two axes — do the gantry on the servo
side, i.e. one axis, two servos."*

That is a **standard machine-tool practice**, not a dodge: a single pulse/direction train is
wired to both Y drives in parallel. Both drives receive bit-identical commands at the same
instant, so there is no master/slave feature to configure, no electronic cam to tune, and
**no software path by which the two Y commands can differ** — the thing that would have to be
synchronised no longer exists as two things.

✓ **It answers the question that was blocking the purchase.** The previous entry set the
decision rule: no gantry synchronisation → do not buy. The seller's architecture removes the
need for the feature rather than providing it, and the rule is satisfied on those terms.
⚠ The `-ZD`'s missing interpolation is what makes this the *right* advice rather than merely
an acceptable one: two independent axes on a card that cannot interpolate would drift apart
by construction.

#### ✓ This is already the architecture in `smt-firmware`

`smt_firmware::stepgen` was written this way before the seller said it, and for the same
reason. From its own module documentation:

> `/// # ⚠ There is deliberately no `Y1`/`Y2``
> …makes "step Y1 only" a representable — and therefore eventually reachable — state. Instead
> there is one [`GantryAxis::Y`], and the board layer asserts both Y1 and Y2 step pins…

and from its tests:

> `// There is no Y1/Y2 to desynchronise: the gantry vector has exactly two slots,`
> `// so "step Y1 but not Y2" cannot be expressed at all.`

So the host and planner layers need **no change** to adopt the seller's topology. `CoordinatedMove`
plans over X and Y; Y has always been one axis here.

#### ✓✓✓ And the electronic-cam path exists as a fallback — but the seller advises against it

Pressed once more on whether 1:1 following is actually available:

> 是的，带电子凸轮的，可以一比一。但是不建议这样用

*"Yes, it has electronic cam, 1:1 is possible. But I don't recommend using it that way."*

So **both** gantry topologies are available on this unit, and the seller — for the third time
in this negotiation, against their own interest in a quick sale — volunteered the weaker point
of the one we had been asking for.

✓✓ **This retires the last blocking risk in the purchase.** The `-ZD` question was never
"which topology", it was "is there *any* way to drive a two-motor gantry with this card". There
are now two, and they fail for unrelated reasons: the shared pulse train depends on an
**electrical** unknown (can one line driver feed two `PS100` inputs), the electronic cam does
not. If the fan-out measurement comes back marginal, the fallback is configuration, not a
second purchase.

**Why a shared train beats a 1:1 cam on a gantry**, which is the reasoning behind the seller's
advice and is worth writing down because it is the reason to follow it:

- A cam or gear slave is computed. Y2's position is derived from Y1's **after** Y1 has been
  commanded, so the slave trails the master by at least one cycle of whatever engine computes
  it. On a rotary application that lag is harmless. On a gantry it is **racking torque applied
  on every acceleration and every deceleration** — exactly the moments a pick-and-place spends
  its whole life in.
- A shared train has no lag to speak of and nothing to configure: the two drives see the same
  edges on the same wire. There is no ratio to mis-enter and no sign to get backwards.
- ⚠ And a mis-set cam fails **silently** on this machine — `SAFETY-RESIDUALS.md` — where a
  mis-wired shared train fails immediately and visibly, with one motor not turning at all.

⚠ **Evidence grade.** The three points above are general servo reasoning, not a citation from
the `ZMC` manual, which remains unreachable from this environment. What is sourced is the
seller's recommendation itself; the reasoning is offered as why it is credible, not as an
independent proof. ⚠ In particular, the actual cam-engine cycle time of the `-ZD` firmware is
**unknown to us**, so "at least one cycle of lag" is not quantified — it could be negligible.
The recommendation is followed because the shared train is simpler and has no such unknown,
not because the lag has been shown to matter here.

**Decision: buy, wire as one axis into two drives**, with the electronic cam held as the
documented fallback if the parallel-drive question below resolves badly.

#### ⚠⚠ The seller's actual proposal assumes a **drive** feature the `PS100` does not have

Corrected by the seller, who had been describing something else entirely:

> 不是这个意思，现在的驱动器有龙门功能的，驱动器间有主从，给一个驱动器发脉冲就好了

*"That's not what I meant. Modern drives have a gantry function — there is a master/slave
relationship between the drives, so you only send pulses to one drive."*

So the topology they were recommending is **drive-level gantry**: the controller commands one
axis into the Y1 drive, and **Y1's drive** commands Y2 over a drive-to-drive link. That is a
real feature on several current servo families, and where it exists it is the best of the three
options — the sync loop runs inside the drives at their own servo rate, not at the controller's.

⚠⚠ **The `PS100` cannot do it, and this is structural rather than a matter of finding the
right parameter.** A master drive has to hand its position to the slave, which needs either a
pulse/encoder **output** or a real-time drive-to-drive bus. `CN1`, as read out of §4.4 (pages
15–21) and recorded in §3f of `HARDWARE-FINDINGS.md`, has:

- **no pulse output** — `PULS±` and `SIGN±` are inputs only;
- **no A/B output** — only `OZ+` (30) / `OZ−` (15), the Z phase, one pulse per revolution;
- `RSA` (26) / `RSB` (10), an RS485 pair used for **parameter access**, not a motion bus.

⚠ The same `OZ±`-only limitation that made racking *detection* unachievable
(`SAFETY-RESIDUALS.md`, hardened 2026-09-20) also makes drive-level gantry unachievable, and
for the same reason: **this drive has no way to tell anything else where its shaft is.** One
missing signal, two consequences.

⚠ **Stated at its real evidence grade:** §7.1's parameter table (pages 53–57) and §4.4's
pinout were both read, and neither contains a gantry or master/slave function. The whole 98
pages were not searched exhaustively for one. But the pinout argument above does not depend on
the parameter list — a feature that needs a wire the connector does not have cannot be enabled
by a parameter.

**So the controller is not at fault and the purchase decision does not move.** What moves is
which of the two *remaining* topologies is used, and both live on the `ZMC` side:

| | mechanism | depends on | status |
|---|---|---|---|
| ~~drive-level gantry~~ | master drive commands slave | a pulse/encoder output on `CN1` | ⛔ **impossible with `PS100`** |
| shared pulse train | one axis output wired to both drives | can one line driver feed two `PS100` inputs | ⚠ open — the fan-out question |
| two axes + e-cam 1:1 | controller computes Y2 from Y1 | nothing unknown | ✓ available, seller advises against |

⚠ **The fan-out question is now load-bearing**, where before it had a comfortable fallback on
either side. It is still answerable two ways: ask the seller for the `ZMC`'s per-axis output
drive capability, or put a meter across the legacy gantry board's `Y 軴 1` and `Y 軴 2` pads —
if they read continuous, the vendor board has been feeding two `PS100` inputs from one net for
years, which settles it empirically.

⚠ **And it is worth saying plainly to the seller that our drives are old**, because their
advice has twice been calibrated to modern hardware. They are being helpful about a machine
they cannot see.

#### ⚠⚠ Fifth suffix warning: `ZMC304X-1` is not the unit that was verified

The owner reports asking the seller to ship a **`ZMC304X-1`**. Every answer obtained in this
negotiation — 5 V pulse output, no interpolation, electronic cam present, 4 axes — was given
about the unit whose label was photographed: **`ZMC304X-ZD`**, `S/N 304XZD200100360`.

~~Two readings, and they are not equally harmless:~~

1. ~~**`-1` is a quantity** — "`ZMC304X` ×1" — in which case nothing has changed. This is the
   likelier reading and the way such listings are usually written.~~
2. **`-1` is another variant suffix** — ✓✓ **and this is the one that is true.**

⚠⚠ **Corrected 2026-09-21, by the factory hardware manual the owner supplied**
(`ZMC304X306X 运动控制器硬件手册` v1.3). §2.1.1 订货信息 lists `-1` as a **documented ordering
variant**, and I had called it "likelier a quantity". That reading was wrong, and it is left
struck through rather than deleted, per this project's own rule.

| model | 规格描述 |
|---|---|
| `ZMC304X` | 4 轴，点位，**直线**，**圆弧**，电子凸轮，**连续轨迹运动**，机械手指令 |
| **`ZMC304X-1`** | **4 轴，点位，电子凸轮。** ← the most reduced variant in the table |
| `ZMC304X-2` | 4 轴，点位，**直线**，电子凸轮 |
| `ZMC304X-6` | 4 轴，点位，**直线**，**圆弧**，电子凸轮 |
| `ZMC304X-R` | `ZMC304X` + 蜘蛛手机械手指令 |

✓ **This corroborates the seller rather than contradicting them.** 「这款不支持的插补的，有电子
凸轮」 is precisely the `-1` row: point-to-point plus electronic cam, and nothing else. The
seller described the product accurately, from the factory's own catalogue, without being asked.

⚠ **It is also more reduced than this document assumed.** The earlier entry treated the gap as
"no interpolation" meaning no arcs/contouring. The table shows `-1` has no **直线** either —
no linear interpolation at all. The argument for why that is survivable is unchanged and, if
anything, better stated for it: this machine's moves are point-to-point, and `CoordinatedMove`
exists to make a move *predictable and time-optimal*, not because a curved or unsynchronised
path would place a part wrongly. What the host loses is a controller-side guarantee that X and
Y arrive together; the planner already computes matched per-axis durations, so it can issue
independent axis moves that finish together. ⚠ Recorded as **a host-side obligation that is now
load-bearing**, not as a non-issue.

⚠ **`ZMC304X-2` adds 直线 for what may be a small price difference.** Worth one question to the
seller before paying, since it would put that guarantee back in the controller where it is
cheaper to trust.

⚠ This document's own standing rule — *no manual, no purchase* — has now been paid for four
times (`-F`, `N`, the unmarked vendor boards, `-ZD`). **Resolve it before money moves**, by the
cheapest possible means: ask the seller to photograph the label of the unit actually being
shipped and compare it character by character against `304XZD200100360`. A photograph costs
nothing and a wrong controller costs the schedule.

#### ⚠ What it does **not** fix, and must not be described as fixing

⚠⚠ **Racking is still undetected, and this changes nothing about that.** Identical pulse trains
are not identical positions. Each `PS100` closes **its own** position loop against **its own**
encoder; a load imbalance, a stiff bearing, or a different tuning gives the two drives
different following errors at the same instant, and each drive corrects only itself. Nothing
compares Y1's position against Y2's — `CN1` returns only `OZ±`, one pulse per revolution
(`SAFETY-RESIDUALS.md`, hardened 2026-09-20). The residual stands exactly as written.

What this topology removes is one **cause** of racking — divergent commands. It removes no
**consequence**, and it adds no detection.

#### Three practical items it opens

1. ⚠ **Squaring the beam becomes impossible through the controller.** With one shared train
   there is no way to jog Y1 without Y2, which is precisely how a gantry is squared after
   assembly or after a crash. Three ways out, in order of preference: use the **spare fourth
   axis** as a temporary independent Y2 channel for commissioning only; or drop `SON` (`DI1`,
   `CN1` pin 20) on one drive and jog the other, which is electrically trivial and needs a
   switch; or square mechanically against hard stops and never re-square electrically.
   ⚠ **Whichever is chosen must be decided before wiring**, because the first one changes the
   cable plan.
2. ⚠ **Can one axis output drive two drive inputs in parallel?** A differential line driver
   feeding two receivers doubles the load current. The `PS100` manual §4.4 does not state a
   differential input current for `PULS±`/`SIGN±`, and the `ZMC304X`'s per-axis output drive
   capability is not documented to us either — ⚠ **two unknowns multiplied, on the one signal
   the whole gantry depends on.** Ask the seller; if the answer is not definite, a pulse
   distributor/repeater is the cheap insurance. Do not simply try it and see: a marginal drive
   fails as intermittent missed pulses, which is indistinguishable from a mechanical problem
   and would cost weeks.
3. **The spare axis.** Four axes; X and Y take two. The remaining two are free for the
   commissioning Y2 channel above, or for `R`, or held.

#### ⚠ The legacy board drove two Y channels — and that was never actually proved

`§3` of this file records `Y 軴 1` and `Y 軴 2` as separate silkscreened headers with separate
4-conductor bundles, and concludes the vendor controller emits two Y trains. ⚠ It also records
the check that would prove it and **has still not been done**: continuity between the
corresponding pads of the two headers, board unpowered. Continuous = one net fanned out for
wiring convenience; open = two channels.

If that meter reads **continuous**, then the legacy machine already did exactly what this
seller recommends, and the "two independently commanded Y axes" hazard in §3 was never real on
this machine. That is a two-minute measurement which either confirms or retires a standing
hazard note, and it is now also the cheapest evidence available for whether two `PS100` inputs
in parallel are electrically acceptable — the vendor board would have been doing it for years.

### The wiring, which the signal names now make derivable

Five conductors per axis. `ZMC304X` `AXIS` (`DB26`) → `PS100` `CN1`:

| controller | → | drive | pin |
|---|---|---|---|
| `PUL+` | → | `PULS+` | 5 |
| `PUL−` | → | `PULS−` | 21 |
| `DIR+` | → | `SIGN+` | 6 |
| `DIR−` | → | `SIGN−` | 22 |
| `GND` | → | `GND` | 11 |

✓ **`PULLHI` (pin 7) is not used** — it exists for open-collector wiring only. A differential
connection needs **no series resistor** either, which removes the `R1` calculation of §4.4.3
entirely.

Worth adding, and cheap:

| | | | |
|---|---|---|---|
| axis enable output | → | `SON` (`DI1`) | 20 |
| axis alarm input | ← | `DO2` alarm output | 33 / 34 |

⚠ The second one closes a gap this week exposed painfully: **the host would learn that a
drive has alarmed without anyone photographing a seven-segment display.** Combined with the
`RS485` on `CN1` (which can carry the alarm *code*), the blindness that made `Er-4` take days
to identify is removable.

~~⚠ Exact `DB26` pin *numbers* are still needed before wiring — the signal names are
established, their pin positions are not. From the seller or the hardware manual.~~
✓✓✓ **Closed 2026-09-21 from the factory manual** — see the pinout below.

### ✓✓✓ The `DB26` axis pinout, from the factory manual (2026-09-21)

The owner supplied `ZMC304X306X 运动控制器硬件手册` v1.3. §2.2.8 轴接口信号 gives the pinout
this document had been carrying as its one blocking gap. **It is no longer inferred.**

The connector is a **26-pin high-density D-sub, female on the controller** (so the cable end is
male). The manual prints the numbering: row 1 runs `1…9`, row 2 `10…18`, row 3 `19…26`.

| pin | signal | 说明 | | pin | signal | 说明 |
|---|---|---|---|---|---|---|
| 1 | `EGND` | 外部电源地 | | 14 | ⚠⚠ `0VCC` | **+24V 输出**（建议仅供伺服 IO） |
| 2 | `IN24-29` / `ALM` | 通用输入，建议做驱动报警 | | 15 | 备用 | |
| 3 | `OUT12-17` / `ENABLE` | 通用输出，建议做驱动使能 | | 16 | 备用 | |
| 4 | `EA−` | 编码器输入 | | 17 | `EA+` | 编码器输入 |
| 5 | `EB−` | 编码器输入 | | 18 | `EB+` | 编码器输入 |
| 6 | `EZ−` | 编码器输入 | | 19 | `EZ+` | 编码器输入 |
| 7 | ⚠ `+5V` | 电源输出 | | 20 | `GND` | 数字地 |
| 8 | 备用 | | | 21 | `GND` | 数字地 |
| **9** | **`DIR+`** | 伺服或步进方向输出 | | **22** | **`DIR−`** | 伺服或步进方向输出 |
| 10 | `GND` | 数字地 | | **23** | **`PUL+`** | 伺服或步进脉冲输出 |
| **11** | **`PUL−`** | 伺服或步进脉冲输出 | | 24 | `GND` | 数字地 |
| 12 | 备用 | | | 25 | 备用 | |
| 13 | `GND` | 数字地 | | 26 | 备用 | |

⚠⚠ **Pin 14 is a +24 V output, and it sits in the same connector as the pulse pins.** The
`PS100`'s `PULS±`/`SIGN±` are destroyed above 5 V (§4.4.3 of its own manual). One slipped
conductor between 14 and a pulse input kills a drive — on a machine that already has one dead
drive. ⚠ Pin 7 (`+5V`) is likewise an output, not a signal. **Neither is used in this wiring.**

⚠ **`EGND` (pin 1) is not `GND`.** Pin 1 is the *external* supply ground for the opto-isolated
IO; pins 10, 13, 20, 21 and 24 are the controller's *digital* ground, which is what the
differential pulse pair is referenced to. Using the wrong one is the classic missed-pulse fault.

#### The complete `ZMC` → `PS100` wiring, both ends now read rather than inferred

| `ZMC` `DB26` | signal | → | `PS100` `CN1` | signal |
|---|---|---|---|---|
| **23** | `PUL+` | → | **5** | `PULS+` |
| **11** | `PUL−` | → | **21** | `PULS−` |
| **9** | `DIR+` | → | **6** | `SIGN+` |
| **22** | `DIR−` | → | **22** | `SIGN−` |
| **24** | `GND` | → | **11** | `GND` |

✓ `PULLHI` (`CN1` pin 7) stays unused — it is for open-collector wiring only, and a differential
connection needs no series resistor.

⚠ The manual's own red note, twice: *"如果接了高速差分脉冲口或者编码器必须把控制器 24 脚 GND 和
驱动器 13、25 脚 GND 连接起来"* — the ground tie is **mandatory**, not optional, whenever the
high-speed port or the encoder inputs are used. The `GND` row above is that tie.

⚠ §2.2.8.2 also states: *"速度满足要求时优先使用低速差分脉冲口"* — prefer the **low-speed**
differential port when it is fast enough. Both ports use the same `DB26` pins on the controller
side; what differs is which pins they land on at the drive. At `400 pulses/mm` and 500 mm/s
this machine needs 200 kpps, and the `PS100`'s differential ceiling is 500 kpps, so the
low-speed port is the right one.

**Worth adding, and now pin-exact on the controller side:**

| `ZMC` `DB26` | | → | `PS100` `CN1` |
|---|---|---|---|
| 3 | `ENABLE` (axis output) | → | `SON` (`DI1`) pin 20 |
| 2 | `ALM` (axis input) | ← | `DO2` alarm output, pins 33 / 34 |

⚠ Still open on the **drive** side of those two: the `PS100`'s `DI` common pin, which §4.4 has
and this project has not recorded. The same lookup the bench test needs.

#### ✓✓ The 5 V question, answered better than by the seller's word

§2.2.8.1 and §2.2.8.2 print full wiring diagrams from this `DB26` **directly to a Panasonic A5
servo drive's differential pulse input**, with no level conversion anywhere in the drawing.
That is the manufacturer documenting the port as a 5 V line-driver output against a named 5 V
drive — stronger evidence than either the web summaries or the seller's `5V的`.

⚠ The pre-connection measurement in the arrival checklist **still stands**. It costs five
minutes, and this is a salvage unit of a variant whose firmware already surprised us once.

#### Three more facts from the same manual, worth having before wiring

- **Power** (§2.2.1) is a 3-pin screw terminal: `1 = +24V`, `2 = EGND`, `3 = FG/EARTH`
  (安规地/屏蔽层). 24 V DC, 10 W, no fan.
- ⚠ **`ATYPE` must be set before an axis will do anything**: *"轴使用前，要通过 ATYPE 参数来配置
  轴的使用方式"*. An axis that does nothing on first power-up is unconfigured, not broken.
- **Per-axis IO is one in and one out**, and §2.1's table is explicit that *"轴内输出只能做使能"*
  — the axis output can only serve as an enable. So the `ENABLE`/`ALM` pair above is the whole
  of it; anything else uses the board's 24 general inputs and 12 general outputs.
- The axis connectors are silkscreened `Axis0`…`Axis3` on a `304X` (`…Axis5` on a `306X`).

### ✓ Bought and delivered: `ZMC304X-1` (2026-09-21)

The owner bought the `-1` and the unit is in hand. ⚠ It is the variant §2.1.1 defines as
**点位 + 电子凸轮 only** — no 直线, no 圆弧 — which this document accepted on the reasoning above:
the gantry pair is a shared pulse train that needs neither, and matched per-axis durations are
the host planner's job. That obligation is now real, not hypothetical.

#### ⭐ The bring-up order, and why step 2 is not a formality

⚠⚠ **Nothing connects to a `PS100` in any of this.** The `X` drive is dead (§3f) and the two
`Y` drives are unproven until the bench test. Every step below is the controller alone.

**0. Photograph the label.** The negotiation produced two model strings — `ZMC304X-ZD` on the
photographed unit (`S/N 304XZD200100360`) and `ZMC304X-1` on the order. Record what the
delivered unit actually says, and against which serial. Costs nothing, and this project has
paid four times for an unread suffix.

**1. Power, and nothing else.** The 3-pin screw terminal (§2.2.1): `1 = +24V`, `2 = EGND`,
`3 = FG/EARTH` to the cabinet earth. `POWER` and `RUN` should light; `ALM` should not.

#### ⚠⚠ Where the controller's 24 V comes from is a design decision, not a shopping question

§2.2.1 and §2.1 settle the easy half: **24 V DC, 10 W** — about **0.42 A**, no fan — into a
3-pin screw terminal, `1 = +24V`, `2 = EGND`, `3 = FG/EARTH`. The current is trivial. Which
**rail** it comes from is not.

**The question that matters: does the E-stop cut this supply?** Both answers have a failure
mode, and picking by accident means getting one of them by accident.

| | what happens on E-stop | cost |
|---|---|---|
| controller on an **E-stop-cut** rail | the controller dies mid-move | its counted position is lost; the machine cannot know where it is on restart |
| controller on an **uninterrupted** rail | drives lose power, controller keeps running | ⚠ it keeps emitting pulses into dead drives and **its position silently becomes a lie** |

✓ **The standard answer is the second one, plus a wire**: the controller stays powered, and an
**auxiliary contact of the E-stop goes into one of the board's 24 general inputs** so the
software knows. It can then stop generating pulses, mark its position invalid, and refuse to
run until a re-home. Without that wire the second row is strictly worse than the first.

⚠⚠ **This is the first time this project could actually have that wire.** `CLAUDE.md` records
that *which MCU input carries the E-stop state is not mapped in our own firmware*, and
`firmware-stm32f407` has no E-stop input configured. The `ZMC` arrives with 24 general inputs
and nothing using them. **One conductor from a spare E-stop contact closes a gap this codebase
has carried since the beginning.**

⚠ **And it must not be read as a safety function.** Knowing the button was pressed is
**diagnostics**: it lets software record the stop and refuse a re-arm into a latched button. It
changes **no residual**. `SafetyResidual::AS_BUILT` is unchanged — single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that **needs a
person**, so nothing stops this machine automatically. `SAFETY-RESIDUALS.md` §"What the E-stop
does and does not buy you" still applies line for line: one channel, one welded contact defeats
it, no EDM tells software whether the contactor actually opened, and it does not cut pneumatics
— a held part stays held.

#### The supply itself

⚠ **Do not share a rail with the valve manifold or the relays.** §2.2.1's own note says the
`ZMC3` series is **单电源供电** — a *single* supply feeds the logic, the IO, and the `+24V` that
appears on axis-connector pin 14. So switching spikes from a solenoid valve do not stay in the
valve wiring; they arrive at the axis connector. The manual's FAQ (§4) names interference twice,
once for motor misbehaviour and once for unstable homing.

- **A dedicated 24 V DIN-rail PSU**, or at minimum a separately fused branch of a larger one.
  2–3 A is ample against a 0.42 A load and leaves room for the E-stop contact, sensors and a
  fan later.
- **Fuse the `+24V` feed** (1 A is generous).
- ⚠ **Check polarity with a meter before the connector goes on.** Reverse polarity on a 24 V
  input is not a recoverable mistake.
- **`FG` (pin 3) to protective earth**, short and thick. ⚠ Bond `EGND` to earth at **one** point
  in the cabinet, not at several — multiple bonds make a ground loop, and a ground loop in a
  servo cabinet is exactly the interference the FAQ is describing.

⚠ **Two things about the existing cabinet are unrecorded and should be before anything is
tapped:** what the machine's present 24 V supply is rated at and how loaded it already is, and
whether there is an existing 24 V rail that survives the E-stop. The vendor STM32 boards
presumably stay alive through a stop — the E-stop cuts *motor* power — but that is an inference
from `SAFETY-RESIDUALS.md`, not something anyone has traced. A photograph of the supply's
nameplate settles the first; a meter across it with the button pressed settles the second.

**2. ⭐⭐ The measurement that verifies your own pin counting.** On `Axis0`'s `DB26`, black
probe on **pin 24 (`GND`)**, meter on DC volts, **no drive attached to anything**:

| probe on | expected | if it disagrees |
|---|---|---|
| **pin 14** | **≈ +24 V** | ⛔ **stop** — you are counting pins from the wrong end |
| **pin 7** | **≈ +5 V** | ⛔ **stop** — same |
| pin 23 (`PUL+`) | **under 5 V** | ⛔ ≈24 V → a level converter is needed before anything is wired |
| pin 9 (`DIR+`) | under 5 V | ⛔ same |

⚠⚠ **The first two rows are the point of this step.** A 26-pin high-density D-sub is easy to
read mirrored, and pins 7 and 14 are the only two on the connector whose correct value is known
in advance — so they are a free, self-checking proof of orientation. Getting this wrong and
wiring anyway puts **+24 V into `PULS±`**, and the `PS100` is destroyed above 5 V (§4.4.3 of its
own manual). ⚠ This machine already has one dead drive; it does not need a second.

**3. Ethernet and the lock check.** ✓✓ **Closed 2026-09-21: the controller answers at
`192.168.0.11`**, found by the owner on the delivered unit. The manual prints no default IP —
its FAQ only asks *"控制器 IP 地址是否被修改?"* and *"PC 的网卡 IP 地址是否与控制器一个网段?"* —
so this was a lead from a sibling unit's sticker, and the lead was right.

✓ It also **does not clash** with anything: `192.168.0.0/24` is disjoint from the gantry board's
`192.168.1.0/24` and the head board's `192.168.2.0/24`, so the three can share one switch with
no renumbering. ⚠ Still to check on the same connection: whether it asks for a password — the
seller said `没有密码，可以恢复出厂设置`.

#### ⚠ First contact over Modbus, and three readings of it that do not hold (2026-09-21)

A local agent session on the owner's machine reached the controller at `192.168.0.11` over
**Modbus** and reported: coils all off, discrete inputs all off, holding registers all zero,
input registers `0 = 20`, `1 = 20` → `1 = 18` after the new wiring. ✓ **The link itself is the
finding**: the controller answers, and one value moved, so this is live data and not a stalled
client.

⚠ Three conclusions drawn from that table do not follow, and are recorded because each would
cost real time if acted on:

1. ⛔ *"The native Zmotion port (`libzmotion`) is closed on this device."* **Not established.**
   This repository contains **no Zmotion integration at all** — `libzmotion` appears twice in
   this document and nowhere in any crate — so no tool here has ever opened that port. And a
   controller that `ZDevelop` commissions over Ethernet must have its native port listening.
   "Not tried" and "closed" are different claims; only a port scan from the host settles it.
2. ⛔ *"No input is on, therefore the drives' `ALM` is unwired or inactive."* The second half is
   true and the inference is empty: **nothing was ever wired to those inputs.** The `ALM`
   conductor is a suggestion in this document, not an installed wire. An unwired opto-isolated
   input reading off is its correct state, not evidence about a drive.
3. ⛔ *"All holding registers zero"* as evidence about the machine. ⚠ On a Zmotion controller
   the Modbus register space is a **scratch array that a ZBasic program reads and writes**
   (`MODBUS_REG` / `MODBUS_BIT`); it does not mirror axis position or drive alarms by itself.
   **With no program loaded it is zeros because it is empty**, and the table therefore says
   nothing about the drives either way. ⚠ Evidence grade: this is the Zmotion architecture as
   generally documented, **not** from the hardware manual in hand — that manual explicitly
   defers software to 《ZBASIC 软件手册》, which this project does not have. **That is the next
   document to obtain.**

✓ **And the one live number was the one dismissed.** Input registers `0` and `1` are plausibly
the two AD inputs of §2.2.6 (`AIN0` / `AIN1`, 0–10 V). A small value drifting `20 → 18` with
nothing connected is what a **floating ADC** does. Worth a minute to confirm, because it would
identify two register addresses for free.

✓✓ **One point in the same report is right and worth acting on**: if the old STM32 gantry board
is still wired to any drive's `CN1` while the `ZMC` is also wired to it, **two controllers can
command the same drive** — and two line drivers on one differential pair is an electrical fault
as well as a logical one. The old board's pulse conductors must be off the drive before
anything is commanded.

⚠⚠ **An open question the same report exposes, and it is the racking one.** It speaks of
`axis0`, `axis1`, `axis2` with `axis1` and `axis2` both being `Y`. **That is not the topology
this document settled on.** The seller's advice, and what `smt_firmware::stepgen` already
models, is **one axis output feeding both `Y` drives in parallel** — under which there is no
second `Y` axis to desynchronise, and no cam to configure. If the machine has instead been
wired as two independent `Y` axes on a `-1` that cannot interpolate, then a 1:1 electronic-cam
follow **must** be configured before any `Y` move, and ⚠ **nothing on this machine detects
racking** (`SAFETY-RESIDUALS.md`). Which of the two was actually wired is not yet known here.

⚠ **`ER-13` is also new.** The same report mentions drives showing `ER-13`; this project's
records contain only `Er-4`, on `X` (§3f). The code is not in any document here. It needs the
`PS100` fault table and the axis it appeared on before it means anything.

#### ✓✓ Answered 2026-09-21: `Y` is **two independent axes**, `axis1` and `axis2`

The local session on the owner's machine confirms the wiring: `axis1` and `axis2` each drive
one `Y` drive. ⚠ So this machine is **not** on the shared pulse train the seller recommended
and `smt_firmware::stepgen` models. The question this document asked twice is closed, by the
wiring rather than by a decision.

**Keep it.** Two axes is the better of the two topologies here, and the wiring is done:

| | two axes (as wired) | shared pulse train |
|---|---|---|
| squaring the beam | ✓ **possible** — jog one `Y` alone | ⛔ impossible through the controller |
| per-drive alarm via `ALM` | ✓ distinguishable | ⚠ one input for two drives |
| 1:1 follow | ⚠ must be **configured and verified** — electronic cam | ✓ nothing to configure |
| fan-out question | ✓ moot | ⚠ still unanswered |

⚠ This document earlier listed "squaring becomes impossible through the controller" as the
first practical cost of the shared train, with three awkward workarounds. **The wiring as built
removes that cost**, and pays for it with a configuration step instead — a step that is
checkable, where the shared train's fan-out question was not.

⚠⚠ **What that configuration step must satisfy, before any `Y` move.** `ZMC304X-1` has no
linear interpolation (§2.1.1), so the follow has to come from the **electronic cam** the same
table confirms it has, and which the seller confirmed does 1:1. Until it is set and proven:

1. **Both `Y` couplings stay open.** Nothing on this machine detects racking
   (`SAFETY-RESIDUALS.md`), so the open coupling is the only thing between a wrong ratio and a
   twisted beam.
2. **Prove the follow by eye on the two motor shafts** — same amount, same direction — over a
   *long* jog, counting turns rather than judging "it moved". A wrong ratio looks correct over
   a short move.
3. ⚠ **A wrong sign is the dangerous case**, and it is not hypothetical here: §3f recorded the
   two `Y` drives reporting *opposite* rotation (`r 190` / `r -190`). Direction is fixed by
   `PA15` (指令脉冲方向取反) at the drive, or by the cam's sign at the controller — decide which
   and use only that one, or the two corrections cancel and the next person cannot tell which
   is in force.

#### ✓ `ER-13` = overload — and where it appeared decides what it means

The local session reads `ER-13` as **overload** from the drive manual. Recorded, and its
instruction is right: a drive showing it gets no command until `B0` (winding resistance, by
hand) has passed.

⚠⚠ **One inference worth drawing.** §3f records that the couplings were **open** during the
2026-09-19 session. An overload alarm on a motor that is turning **nothing** is not a
mechanical-load fault — there is no load. With the coupling open, `ER-13` points at the
electrical side: a shorted or open winding, a wrong `U`/`V`/`W` order driving the motor against
its own feedback, or a drive fault. ⚠ Which axes showed it is still unrecorded here.

#### ⚠ The `P100S` / `PS100` spelling — a legitimate flag, already resolved, and one check settles it

The local session notes the nameplate photograph reads `P100S-40N` while every document here
says `PS100`, and warns that if the manual read here is the wrong product, the `CN1` pin
numbers in the wiring table (5, 21, 6, 22, 11) cannot be trusted. ✓ **That is exactly the right
worry to raise**, and it costs a drive if it is real.

It was noticed and resolved when the plate was first read — `HARDWARE-FINDINGS.md` §3f says so
in place: *"the plate reads close to `P100S-40N`; the manual's own naming rule (below) confirms
the family is spelled `PS100`, so the plate reading is corrected here."* The rule is §2.2 (p. 6)
of that manual: **`P-S-100-40-□□□`**, with the fifth field 特殊规格：客户定制.

⚠ **Stated at its real strength:** that resolution rests on one line of the manual matching a
plate that is genuinely ambiguous between `PS100` and `P100S`. It is good evidence, not proof.

✓ **And there is a decisive empirical check already on the bench list, which now has a second
purpose.** `PA1` (型号代码) is read-only and the drive derives it from the encoder. Table 7-1
lists what a `PS100-40` recognises: `40-00130`, `40-00330`, `60-00630`, `60-01330`, `60-01930`,
`80-01330`. **If `PA1` reads one of those, the manual is the right manual and the pin numbers
stand. If it reads something absent from that table, stop and do not wire by them.**

#### ⛔ "Only port 502 is open, therefore there is no command path" — a non sequitur (2026-09-21)

A TCP scan of `192.168.0.11` found port **502** and nothing else, and the local agent session
concluded that *"the ports the Zmotion library uses for `MOVE` are closed"*. ⚠ **That does not
follow, and acting on it sends the owner looking for a label photograph instead of the one
thing actually missing.**

- `ZDevelop` commissions every `ZMC` **over Ethernet**. A command path over the network
  therefore exists by construction. If 502 is the only open TCP port, the likeliest reading is
  that **the native protocol is on 502** — vendors commonly reuse that number, which is exactly
  why a scanner labels it "Modbus".
- ⚠ The scan was almost certainly **TCP only**. Zmotion may discover or command over **UDP**,
  which a TCP scan cannot see: `sudo nmap -sU -p- --max-retries 1 192.168.0.11`.
- ⚠⚠ **A port scan cannot answer this question at all.** "Closed" and "no client was ever run
  against it" produce the same scan. The only thing that settles it is running a real client.

✓ **The same report is right about one thing**: with no program loaded, writing a Modbus
register moves no motor — it changes a number in an empty scratch array. That is true, and it
is a reason to prefer the path below, not evidence that the network is shut.

#### The blocker is the SDK, not the model number

Two paths exist, and one is clearly right:

| | how | needs |
|---|---|---|
| **A — `libzmotion.so` on Linux** | direct axis commands, **no program on the controller** | the Linux SDK: `libzmotion.so`, `zmotion.h`, `zmcaux.h`, `zmcaux.cpp` |
| B — `ZDevelop` on Windows | load a ZBasic program that reads Modbus, then command through it | a Windows PC, plus a second layer to maintain |

**A is the path this document chose from the start** and the one `smt-linux` is built for.
⚠ The SDK is not in this repository and **cannot be fetched from this environment** — every
Zmotion domain is blocked by the egress policy, six tried and confirmed. It has to come from
the seller or Zmotion's site, and it is a single request:

> 您好，麻烦发一下 Linux 版的 SDK：`libzmotion.so`（64位），还有 `zmotion.h`、`zmcaux.h`、
> `zmcaux.cpp`。我用 Linux 开发，不用 Windows。谢谢！

⚠ **The model number and the hardware manual are not blockers** — `ZMC304X-1` is known and the
factory manual v1.3 is read and recorded in this document. Any session asking for the label
photograph should read this file first.

#### How the `Y` topology answers itself

This document has asked twice which way `Y` was wired — one axis output into both drives, or
two independent axes. ⚠ **It does not need to be asked again**: the first `Y` jog answers it.
Both motors turn → shared pulse train, nothing to configure. One motor turns → two axes, and a
1:1 electronic-cam follow must be set before the couplings go on.

⚠⚠ **Until the direction and the synchrony of `Y` are confirmed by eye on the motor shafts, both
`Y` couplings stay open.** Nothing on this machine detects racking (`SAFETY-RESIDUALS.md`), so
the open coupling is the only thing standing between a wrong answer and a twisted beam.

**4. ⚠ Plan the network before wiring it — this machine will have three subnets.**

| node | address |
|---|---|
| gantry board | `192.168.1.116:1000` |
| head board | `192.168.2.116:2000` |
| `ZMC304X-1` | `192.168.0.x` (to be confirmed) |

⚠⚠ And `docs/live-udp-validation.md` records a hard constraint: **the host must be at
`192.168.1.106`** or the gantry board's telemetry never arrives. So the PC needs an IP alias on
each of the three subnets, one unmanaged switch, and STP cable in a servo cabinet.

#### ⚠ The switch, and the one thing it does not do (2026-09-21)

The owner has bought an unmanaged switch so the existing board network and the new controller
can share one PC. That is the right part to buy, and it is worth being exact about what it
does: **a switch is layer 2. It does not bridge subnets and it does not route.** Three
different `/24` networks on one switched segment is perfectly normal — what makes them reachable
is not the switch but the host holding an **address on each**, as aliases on the *same* network
card. One NIC is enough; three NICs would be the wrong answer to the same problem.

| node | address | notes |
|---|---|---|
| gantry board | `192.168.1.116:1000` | telemetry → `192.168.1.106:6666` |
| head board | `192.168.2.116:2000` | ⚠ its telemetry peer is **not established** — see below |
| `ZMC304X-1` | **`192.168.0.11`** | ✓✓ **confirmed 2026-09-21** — read off the delivered unit |
| **host** | `192.168.1.106` + `192.168.2.106` + `192.168.0.x` | aliases on one interface |

On the Linux host (the capture in `live-udp-validation.md` was taken on `enp2s0`):

```
sudo ip addr add 192.168.1.106/24 dev <iface>
sudo ip addr add 192.168.2.106/24 dev <iface>
sudo ip addr add 192.168.0.106/24 dev <iface>
```

⚠⚠ **`192.168.1.106` is exclusive.** `docs/live-udp-validation.md` records that the gantry
controller *"streams telemetry only to that address"* — it is the peer configured inside the
board, not a preference. If a second machine on the switch also takes `.106` — a Windows laptop
running `ZDevelop`, most plausibly — the telemetry goes to the wrong host intermittently, and
the symptom is a link that works until it doesn't. **Give the `ZDevelop` machine any other
address.**

⚠ **Set a default gateway on at most one of the three, and preferably none.** Three default
routes on one interface is a classic source of traffic leaving by the wrong path.

⚠⚠ **An open question this arrangement exposes, worth watching when the head link is brought
up.** `docs/udp-protocol.md` §… records that the vendor binary's IP table holds exactly three
addresses: `192.168.1.116`, `192.168.2.116` and `192.168.1.106` — **one host address, on the
gantry subnet only**. If the head board is likewise configured to send telemetry to
`192.168.1.106`, that is a *different subnet from its own*, which a board with no gateway
cannot reach: it would ARP for an address outside its `/24` and get nothing. Two readings, both
untested:

1. the head board replies to whatever source address sent to it, in which case `192.168.2.106`
   on the host is what receives it; or
2. the vendor host also held a `192.168.2.x` address and the table simply does not show it.

Either way **taking `192.168.2.106` as well costs nothing and covers both**, which is why it is
in the table above. ⚠ Recorded as unverified rather than assumed — the head link has never been
listened to.

⚠ **Cable and cabinet, because this is a servo enclosure.** The manual's own FAQ names
interference twice (§4: *检查控制器和驱动器是否正确接地，抗干扰措施是否做好*; and origin-signal
instability). Use **shielded (STP) patch cable**, earth the switch, and keep the Ethernet runs
out of the motor-power trunking — cross them at 90° rather than running them parallel. A noisy
Ethernet segment in a servo cabinet does not fail cleanly; it drops occasional frames, and the
symptom looks exactly like a software bug.

**5. `ATYPE` first, or nothing will move.** §2.2.8: *"轴使用前，要通过 ATYPE 参数来配置轴的使用
方式"*, and the FAQ's very first row for *电机不转动* is *确认控制器的 ATYPE 有配置正确*.
⚠ **An axis that does nothing on first power-up is unconfigured, not broken.** Knowing that in
advance is worth an afternoon.

**6. Prove the pulse output with no drive attached.** The FAQ's own suggestion:
*"可以用测试软件进行测试，观察脉冲计数等是否正常"* — command a move in `ZDevelop` and watch the
axis position counters track it. Better still, a scope or frequency counter across pins 23/11
shows the real waveform and its amplitude, which settles the 5 V question by measurement rather
than by the Panasonic A5 wiring diagram.

#### Other rows of the FAQ worth having in advance (§4)

| symptom | the manual's first suspects |
|---|---|
| 电机不转动 | `ATYPE` wrong; pulse mode mismatch between controller and drive; a hardware or software limit or the `ALM` signal is active |
| controller pulses but motor does not turn | drive↔motor wiring; drive in alarm |
| motor turns but runs badly | speed/decel beyond the machine's limits; output frequency beyond the drive's input limit; ⚠ **grounding and anti-interference**; the series resistor in the drive's opto input too large, so the working current is too low |
| motor vibrates or overshoots | drive parameters mis-set; accel/decel and speed unreasonable in the application |
| homing position is inconsistent | the origin switch itself; ⚠ **interference on the origin signal** |
| Ethernet will not connect | link LED; a straight cable to a PC that does not auto-MDIX; the controller's IP changed; **the PC not on the same subnet** |

⚠ Two of those rows name **interference**, and this is a servo cabinet. Shielded cable, the
`FG` pin actually earthed, and the mandatory `GND` tie of §2.2.8.1 are not optional polish.

### On arrival, in order

1. ⚠⚠ **Measure before connecting anything.** Controller on 24 V, **no drive attached**,
   meter on DC: `PUL+` to `GND`. Under 5 V → safe. Near 24 V → stop, a level converter is
   needed. This is not distrust of the specification; it is a salvage unit of an undocumented
   variant, and the measurement is definitive where a document is not.
2. **Lock check.** Ethernet, `ZDevelop`, see whether it asks for a password. The sticker on
   the sibling unit (`192.168.0.11`, and `….12` on another) proves these were configured in
   service.
3. **Four `DB26` male connectors** (26-pin high-density D-sub) — order them if the seller
   ships the unit alone. ⚠ When crimping, keep **pin 14 (+24 V)** and **pin 7 (+5 V)**
   unpopulated: neither is used, and pin 14 next to the pulse pins is the one mistake that
   destroys a `PS100`.
4. ⚠⚠ **Prove the `Y` 1:1 follow, with both motors uncoupled from the beam.** ⚠ Updated
   2026-09-21: the machine is wired as **two independent axes**, `axis1` and `axis2`, not the
   shared pulse train — so this check is of the **electronic cam**, not of a fan-out. Configure
   `axis2` as a 1:1 follower of `axis1`, jog `Y`, and confirm **both** motors turn by the same
   amount and in the matching direction. ⚠ Verify by **turn count over a long jog**, not by "it
   moved": a wrong ratio looks correct over a short move. This must be tested **before** either
   motor is bolted to the gantry, because ⚠ **nothing on this machine detects racking**
   (`SAFETY-RESIDUALS.md`), and the first evidence of a problem would otherwise be a twisted
   beam.

### ⭐ Opening the controller ourselves — 2026-09-21 (owner's decision)

Owner: *"forget the seller — they have never worked open source, they only ever used the
vendor's software. We have to work it out ourselves."*

✓ **Right call, and this project has already done the harder version of it.** `docs/udp-protocol.md`
was produced by decompiling the vendor's .NET assembly, decrypting a ConfuserEx string table
and reading the datagram grammar out of the IL. Compared with that, a live controller that
answers on a documented port is a friendly target.

⚠ One distinction the previous entry blurred and should not have: **"get the SDK" and "ask the
seller" are not the same task.** Zmotion publish `ZDevelop` and the Linux SDK from their own
download pages. This environment cannot reach them — every Zmotion domain is egress-blocked,
six tried — but the owner's machine can, and that is a download, not a favour. It stays on the
list as the cheapest path; it is simply no longer the *only* path.

#### ⭐⭐ Track 1 — the RS232 console, and the line in the manual that gives it away

The FAQ (§4, p. 15) answers *控制器串口连接不上* with:

> 串口参数是否被运行程序修改，可以通过 **`?*SETCOM`** 查看当前所有串口配置。

⚠⚠ **`?*SETCOM` is a typed textual command.** That single line establishes that the controller
accepts **ASCII commands and answers them** — there is a console in this firmware. If it takes
`?*SETCOM`, the ZBasic verbs this machine needs (`ATYPE`, `BASE`, `UNITS`, `SPEED`, `MOVE`,
`DPOS`, `MPOS`) are candidates for the same channel, with **no SDK and no program load**.

The port is on the front (§2.2.3), a 9-pin D-sub:

| pin | signal |
|---|---|
| 2 | `RXD` |
| 3 | `TXD` |
| 5 | `EGND` |
| 9 | `E5V` — 5 V out, for powering a text panel |

⚠ The manual's own note: *与电脑连接需要使用双母头的交叉线* — connecting to a PC needs a
**null-modem (crossover) cable**, female-to-female. A straight-through cable will look dead.

**The experiment, which costs a USB-RS232 adapter and an hour:**

1. Null-modem to the `DB9`, `screen`/`minicom` on the Linux host.
2. ⚠ Baud is unknown and `?*SETCOM` is the command that would tell us — a bootstrap problem.
   Sweep the usual rates (`9600`, `19200`, `38400`, `57600`, `115200`), 8N1, and at each one
   send `?*SETCOM` followed by CR and then CRLF.
3. Any intelligible reply → **we have a command channel**, and the whole SDK question becomes
   optional rather than blocking.
4. Then, in order and with couplings open: read `ATYPE` on each axis, set it, read `DPOS`/`MPOS`,
   and only then attempt a short `MOVE`.

⚠ If the console exists on serial it is very likely the same protocol on TCP 502, which would
explain a scan that sees one port and a Modbus client that gets sensible answers from it.

#### ⭐ Track 2 — map the Modbus space properly, in parallel and for free

The local session read **two** registers and concluded the table was empty. ⚠ A two-register
window is not a map. The address space itself is information:

1. **Sweep** holding registers, input registers, coils and discrete inputs across a wide range,
   recording for each address whether it returns a value or a Modbus **exception**. The
   boundary between "answers" and "illegal data address" *is* the map.
2. ⚠⚠ **Then make the machine move something and look again.** Turn each motor shaft **by hand**
   — couplings open, drives unpowered — and re-read. **Any register that tracks the shaft is the
   encoder feedback**, and it identifies which axis is which at the same time. This is the single
   highest-value read on the list and it needs no software on the controller.
3. Compare against the input registers already seen drifting (`0 = 20`, `1 = 20 → 18`), which
   look like the two AD inputs of §2.2.6 floating.

⚠⚠ **Safety for the write experiments.** Blind-writing registers on a controller wired to three
servo drives can, in principle, command motion. Do every write with **drive power off** first,
and keep **both `Y` couplings open** throughout — nothing on this machine detects racking
(`SAFETY-RESIDUALS.md`). Reads are unrestricted; writes are not.

#### ✓✓✓ Track 3 closed: the Linux SDK is downloaded (2026-09-21)

The local session found the SDK on Zmotion's own site and fetched it —
**`libzmotion.so` and `libzmcaux.so`, Linux 64-bit, no external dependencies, 298 exported
functions**, with `ZMC_OpenEth` among them. ✓ **The blocker named in this document is gone**,
and it went the way the previous entry said it would: a download from the vendor, not a favour
from the seller.

⚠ **One wrong turn to correct, cheaply.** The package taken was *Linux C Sharp (64-Bit)*, whose
`Zmcaux.cs` is **132 lines with zero `DllImport` declarations** — it is not the P/Invoke
binding and carries no signatures. Nothing can be derived from it. **The package with the
authoritative declarations is the Linux C/C++ one: `zmotion.h`, `zmcaux.h`, `zmcaux.cpp`.**
⚠ The Windows SDK's headers are an equally good source — the API is identical across
platforms, only the binary differs.

⚠⚠ **Do not reconstruct signatures from `nm`.** C symbols carry **no type information**: seeing
`ZMC_OpenEth` in the export table says the name exists and nothing about its arguments. Guessing
an FFI signature — an `int` where a pointer belongs, a missing out-parameter — on a library whose
purpose is to command three servo drives is precisely the class of mistake this project refuses
elsewhere. **The headers, or nothing.**

#### ⭐ One grep that could collapse the whole FFI surface

```
nm -D --defined-only libzmcaux.so | grep -i -E 'execute|command|direct_command'
```

If **`ZAux_Execute`** (or an equivalent) is exported, it takes a **ZBasic command string** and
returns the controller's reply — which is the console this document hypothesised from the
manual's `?*SETCOM` line, reachable through **one** FFI function. Every verb this machine needs
(`ATYPE`, `BASE`, `UNITS`, `SPEED`, `MOVE`, `DPOS`, `MPOS`, `AXISSTATUS`) then becomes a string,
and the Rust binding shrinks to `open`, `execute`, `close`.

⚠ Also worth one command: whether the exports are `extern "C"` or C++-mangled, because it
changes how the binding declares them —

```
nm -D --defined-only libzmotion.so | grep -i openeth
```

A plain `ZMC_OpenEth` is C linkage; a `_Z…` symbol is not.

#### The first connection is read-only, and it repeats the hand-turn experiment better

✓ The local session's instinct — *first a read-only connection, no motion commands* — is right.
The order:

1. `ZMC_OpenEth("192.168.0.11", &handle)`.
2. Read **`ATYPE`** on axes 0–3. ⚠ An axis that does nothing later is unconfigured, not broken
   (§2.2.8), so this is also the answer to a question that has not been asked yet.
3. Read **`AXISSTATUS`** per axis — alarms and limit states, which is the first time this
   project could see a drive fault without photographing a seven-segment display.
4. ⭐⭐ Read **`MPOS`**, then **turn each motor shaft by hand** — couplings open, drives
   unpowered — and read again. Same experiment as the Modbus register diff, but through a
   documented API instead of guessed addresses: **whichever axis's `MPOS` moves is that shaft**,
   which names `axis0`/`axis1`/`axis2` against `X`/`Y1`/`Y2` for the first time.

⚠⚠ **Nothing in that list commands motion, and nothing should until** the `PA1` check confirms
the drive manual, the `B2` bench test has passed on both `Y` drives, and the 1:1 cam is proven
by turn count with **both `Y` couplings still open** — nothing on this machine detects racking
(`SAFETY-RESIDUALS.md`).

**Next deliverable here:** the headers' declarations for `ZMC_OpenEth`, `ZMC_Close` and the
handful of `ZAux_Direct_*` reads above — paste them and the Rust binding gets written against
real signatures.

#### ✓✓✓ The console exists, and the controller answered (2026-09-21)

`ZMC_DirectCommand` takes a **ZBasic command string over the network** and returns the reply —
the remote console this document predicted from the manual's `?*SETCOM` FAQ line. The local
session connected with the official library and read the machine. ⚠ It also recorded its own
correction: *"my earlier conclusion — only 502, therefore no way in — was wrong."*

| query | reply | what it means |
|---|---|---|
| firmware / model / serial | `4.4000` / `304` / `191202275` | ⚠ the firmware serial is **not** the label's `304XZD200100360`; two different identifiers, not yet a contradiction |
| `ATYPE` axes 0–3 | `7 7 7 7` | ⚠ **verify, do not assume** — see below |
| `UNITS` | `1` | ✓ one unit = one pulse, so `MOVE(500)` is 500 pulses |
| `DPOS` / `MPOS` | all `0` | expected; nothing has moved |
| `AXISSTATUS` | all `0` | ✓ no axis-level error |
| `AXIS_ENABLE` | all `1` | ⚠⚠ **the axes are enabled** — consequences below |
| `ALM_IN` | `-1` | ✓ no alarm input assigned; the controller **cannot see a drive alarm**, exactly as recorded earlier |
| `FS_LIMIT` / `RS_LIMIT` | `±200,000,000` | ⚠⚠ soft limits are **effectively off** |
| `AIN(0)`, `AIN(1)` | `19`, `19` | ✓✓ **confirms the prediction**: Modbus input registers 0 and 1 are the two floating AD inputs of §2.2.6 |

⚠ **`ATYPE = 7` is reported here as read, not as understood.** The local session glossed it as
"all four axes set to pulse output", which is plausible and unverified — the `ATYPE` code table
lives in the ZBasic software manual, which this project still does not have. ⚠ It matters: an
`ATYPE` that selects the wrong pulse format (quadrature rather than pulse+direction, say) moves
a motor in a way nobody predicted. **Get the table and check the number against it before any
axis is commanded into a live drive.**

⚠⚠ **`AXIS_ENABLE = 1` has a consequence nobody has drawn yet.** If the controller's per-axis
enable output (`DB26` pin 3) is wired to the drives' `SON`, the drives are **energised now** —
which means the motor shafts are **held** and cannot be turned by hand. The hand-turn experiment
that identifies which axis is which requires the opposite. **Drop the enable, or drop drive
power, before trying to turn a shaft.**

⚠⚠ **Soft limits at ±2×10⁸ are off in practice.** Harmless for a 5 mm test with the couplings
open; not harmless later, when a wrong sign or a mis-set ratio runs an axis into a hard stop
with nothing to catch it. Set real values before the couplings go on.

#### ⭐⭐ Which axis moves first: **`axis3`** — the one with nothing attached

The local session offered `axis0` (`X`) or `Y`. ⚠ **Both are the wrong first choice, and there
is a third that is strictly better.**

- **`axis0` = `X` is the worst of the three.** §3f established that the `X` drive is faulty — it
  raises `Er-4` with `CN1` **physically disconnected**, which alarm 4's own first row attributes
  to a circuit-board fault. A motor that does not turn there proves nothing, because it is
  already predicted.
- **`Y` is unproven.** `B2` has not been run on either `Y` drive, and the 1:1 follow is not yet
  configured.
- ✓✓ **`axis3` has no drive on it.** Three drives occupy `axis0`/`1`/`2`; the fourth axis is
  free. Commanding it can move nothing and damage nothing, and it still proves the whole command
  path — library, link, parser, motion engine — end to end.

⚠ **And one distinction the plan needs before it is run: `DPOS` moving does not prove pulses
left the connector.** `DPOS` is the *demanded* position, computed inside the controller; it
advances whether or not a single edge reaches a drive. It proves the command was accepted, which
is exactly what the `axis3` test is for, and nothing more. What proves pulses are physically
emitted is the drive's own display reacting (`SERVO-CHECK-WORKSHEET.md` A4: *the observable is
the drive's display, not this program's output*), or an instrument on pins 23/11.

⚠ `MPOS` cannot close that gap on this machine either: the `PS100` returns only `OZ±`, one pulse
per revolution, so there is no A/B feedback to read back.

**The order, then:**

1. `axis3` — `MOVE`, read `DPOS`. Proves the command path. Zero risk.
2. A real axis with **drive power off** — `DPOS` advances, and an instrument on pins 23/11 shows
   whether edges are actually emitted.
3. Only after `PA1` confirms the drive manual and `B2` has passed on both `Y` drives: a real axis
   with the drive powered, **coupling open**, watching the drive face.
4. `Y` only after the 1:1 follow is set **and** proven by turn count over a long jog, couplings
   still open. ⚠ Nothing on this machine detects racking (`SAFETY-RESIDUALS.md`).

#### What each track would close

| track | cost | if it works |
|---|---|---|
| **1. RS232 console** | a USB-RS232 adapter + null-modem | a command channel with no SDK — the blocker disappears |
| **2. Modbus sweep** | nothing, an afternoon | the register map, and the encoder addresses identified by hand-turning |
| 3. SDK from Zmotion's own site | a download | the documented path, `libzmotion.so` + headers, and a Rust binding to write |

⚠ Tracks 1 and 2 are **independent and parallel**, and neither depends on anyone answering a
message. That is why they come first.

### ✗ Dorna (东菱) `HMC-G05-V14` — **rejected**

5-axis, Ethernet/CAN/485/USB per the listing. Rejected on criterion 4 and the rule above:

- ❌ **No Linux SDK found.** The nearest indication for this class of DORNA product is
  "SDK support for Windows platforms"
- ❌ **Documentation not findable.** Three search routes reached only a Turkish reseller's
  PDF, which this environment's egress policy blocked. DORNA is a real automation
  manufacturer; this specific card's manual is not reachable
- Neutral: 5 axes is not an advantage when 3 are needed

⚠ Rejected on *absence of evidence*, honestly labelled as such. If its Linux library and
manual surface, the hardware may well be fine. But an undocumented controller fails the rule
above before its specification is even reached.

---

## What the chosen controller still cannot fix

⚠⚠ **Racking detection.** `CN1` gives out only the encoder's `Z` phase (`OZ+` 30 / `OZ−` 15)
— no `A`/`B`. A controller with encoder inputs therefore still cannot compute
`Δ_rack = |CNT_Y1 − CNT_Y2|` from these drives. One pulse per revolution is ~10 mm at a 10 mm
lead, against a spec bound near 0.5 mm.

The controller is *ready* for it; the drives are not. Closing that residual needs drives with
`A`/`B` output, external scales on the `Y` axes, or a partial `RS485` poll. See
`SAFETY-RESIDUALS.md`.

---

## Sequencing

1. **One `PS100-40` replacement drive.** This is what gets the machine moving again, and it
   is the only purchase that is actually blocking.
2. The free confirming test first, if wanted: a known-good `Y` motor and encoder on the `X`
   drive with `CN1` off. Still `Er-4` → certain.
3. **Only then** the controller, chosen from a working machine rather than a stopped one, so
   that anything that misbehaves afterwards has a known-good reference to be compared against.

⚠ Commissioning a new control system against hardware that is itself broken is the worst
available position to debug from, and is how three days became a week.
