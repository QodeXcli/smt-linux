# Safety residual register

> **This machine has a working hardware E-stop.** Confirmed by the owner on
> 2026-09-07: it cuts motor power, and the controller stays locked out until the button
> is released. What it is *not* is a safety domain — single channel, no monitoring, no
> guard. Read this page before working on any code path that commands motion.

This is the human-readable companion to `smt_contract::safety_state::SafetyResidual`.
The enum is the authority — it is what the code checks and what the tests assert on —
and this page explains each entry. If the two disagree, the code is right and this page
is stale.

## What a residual is

A residual is a known, accepted gap between the safety posture ARCH-SMT-3.1 assumes and
the posture this machine can actually deliver. Residuals are enumerated as data rather
than described in comments so that they can be counted, displayed to the operator,
asserted on in tests, and blocked on at arm time. A residual disappearing from the enum
is a hardware change, not a code cleanup.

## Hardware change log

**2026-09-07 — E-stop confirmed present and readable.** Owner confirmation, in two
separate statements: the fitted button is a *power-path interlock* (it removes motor
power upstream of firmware logic, so it stops the machine with the MCU held in reset),
and the machine *will not operate until it is released* (so its state reaches the
controller as an input, not only as a power cut).

Consequences, applied in the same commit as this entry:

- `SafetySnapshot::as_built()` is now `state: HardwareEstopPresent`,
  `hardware_estop_wired: true`.
- `SafetyResidual::AS_BUILT` shrank from four entries to three.
- `NoHardwareEstop` and `EstopStateNotObservable` both became **inactive**. Both variants
  stay in the enum: they correctly describe machines wired differently, and keeping them
  apart is what makes `hardware_estop_wired` mean something.
- Every `⚠` note in the codebase that said "there is no hardware E-stop" was rewritten to
  what is actually true — see the standing rule at the bottom of this page.

⚠ Still open: **which controller input carries the E-stop is not mapped in our own
firmware.** The legacy controller reads it; we have not identified the pin. Until
`docs/SCHEMATIC-WORKSHEET.md` records it, `smt-firmware` must not claim to have read it,
and `firmware-stm32f407` has no E-stop input configured.

**2026-09-18 — all three gantry servos and drives replaced with Delta ASD-A2-0421-F /
ECMA-C20604RS.** Owner's statement, in two parts the same day: first the model numbers, then
"all three of them" when asked which axis. So X, Y1 and Y2 are all new. Full record in
[HARDWARE-FINDINGS.md §6](HARDWARE-FINDINGS.md). This entry is logged **before**
`CLAUDE.md`'s hardware paragraph is corrected, per the standing rule below; the correction
goes in the same commit.

⚠⚠ **Blocking: the `-F` model has no pulse input, and the label confirms it is `-F`**
(MANUAL p. 1-6, and p. 3-79 note 5, "A2-F only supports DMCNET mode"). The gantry board
cannot command these drives by any means; they must be exchanged for `-L` or `-U`. The motors
are correct and stay. Recorded here rather than only in the findings document because the
machine cannot move on its gantry until it is resolved, and because an unusable drive left
wired into a panel is a thing someone will eventually energise.

⚠⚠ **Racking is now a live path with no detector on it.** §"Residual: gantry racking is
prevented by construction, but not detected" below assumed a fixed relationship between the
two Y drives. Two things changed on 2026-09-18, in opposite directions:

- The relationship was a setting inside drives that are no longer fitted, so it is **gone**.
- A photograph of the board settles what that section could only assume: the silkscreen reads
  `X 軴`, `Y 軴 1`, `Y 軴 2` as **three separate headers with three separate bundles**. So
  the controller really does drive two independent Y channels. The racking hazard was written
  conditionally — "*if* Y1 and Y2 are two independently commanded axes" — and the condition
  holds.

Until Y1 and Y2 are re-established with **identical** electronic gear ratios, a mismatch
twists the gantry, and nothing — no sensor, no software — will notice.

⚠ **A linear scale does not retire this.** The owner's plan is full-closed loop with a glass
scale per axis (which is why the `-F` was bought). That removes one *cause* of racking — belt
slip and lost motion, which a motor encoder cannot see — and it is worth having. It adds **no
detector of the twist**: each Y drive closes its own loop on its own scale against its own
commanded position, and nothing compares Y1 with Y2. Written down here because "we added
encoders on the axes" is exactly the kind of improvement that gets mistaken for a safety
function. This adds no register
entry; it removes a hedge from an existing one and makes it materially more likely to be
exercised. ⚠ Per the standing rule, that is a hazard note becoming **more** definite on
confirmed evidence, never less.

Two safety-relevant properties of the new drive, read from the owner's copy of the manual:

- It **has** an `EMGS` emergency-stop digital input (`DI8`, pin 30), and `NL` / `PL` travel
  limit inputs (`DI7` pin 31, `DI6` pin 32). All three are contact-B — **an open input is an
  alarm** — and on this machine nothing drives them, because the limit switches are read by
  the gantry controller board. Commissioning will therefore either wire them closed or set
  `P2-15 = P2-16 = P2-17 = 0`.
  ⚠ **Setting `P2-17 = 0` switches off a real E-stop input on a machine whose only stop is a
  single-channel power-path button that needs a person.** It does not make the machine less
  safe than it was yesterday — the old drive had no such input either — but it is the first
  time this project has had the option and declined it. If it is declined, it is declined
  here, in writing, and not silently in a parameter table.
- The motor's `R` shaft code means **no holding brake** (MANUAL p. 1-7). The gantry axes are
  horizontal, so this is a fact rather than a hazard; it is recorded because "does it have a
  brake" was an open question and is now answered, and because nothing holds the axis when
  power drops.
- **No pulse-capable A2 variant has `STO`** (MANUAL p. 1-6: `STO` is `O` on `A2-E` only, and
  `A2-E` has no pulse input). So the fitted hardware cannot be made to add a drive-level
  safety function, whichever way the `-F` question resolves. ⚠ This is worth stating plainly
  because "we fitted modern servo drives" invites the assumption that safety improved. It did
  not. The E-stop is still the only thing that stops this machine, still single-channel, still
  without external device monitoring or a guard interlock, and it still **needs a person**.

⚠ `SafetyResidual::AS_BUILT` is **unchanged** by this entry. Nothing here fits an existing
residual and nothing here retires one. In particular
`SafetyResidual::NoControllerSideTravelLimit` still holds and is now more pointed: the new
drive's electronic gear ratio is a parameter that, set wrong, produces — in the manual's own
words — *"sudden unintended acceleration"*, on an axis with no software travel limit at
either board.

## The register

| # | Residual | Status | Effect |
|---|---|---|---|
| 1 | `NoHardwareEstop` | **Inactive** (2026-09-07) | Would mean: every stop is software-mediated. |
| 2 | `EstopStateNotObservable` | **Inactive** (2026-09-07) | Would mean: power is cut, but software cannot tell. |
| 3 | `NoRedundantSafetyChannel` | **Active** | A wire break or welded contact is undetected. |
| 4 | `NoExternalDeviceMonitoring` | **Active** | Software cannot confirm drive power actually opened. |
| 5 | `NoGuardInterlock` | **Active** | Operator separation is procedural only. |
| 6 | `UnverifiedRotationFeedback` | **Active** | R-axis angle may be commanded, not measured. |
| 7 | `NoControllerSideTravelLimit` | **Active** (added 2026-09-12) | The boards accept any target; overtravel is prevented by host software alone. |

### What the E-stop does and does not buy you

It buys the one thing software cannot: a stop that works when the software does not. If
the host crashes, the link is cut, or the MCU hangs, pressing the button still removes
motor power.

It does **not** make any of the following go away, and each is why the residuals below
are still active:

- **It needs a person.** Nothing automatic presses it. Every *automatic* stop this
  system produces still travels `sensor -> MCU -> link -> host -> decision -> link ->
  MCU -> drive`, and any single failure in that chain means no stop happens. A runaway
  at 3 a.m. with nobody watching is stopped by nothing.
- **It cuts motor power, not pneumatics.** A vacuum or purge valve that is energised
  when the button is pressed stays energised. A part stays held; a blow stays blowing.
- **It is one channel.** One wire break or one welded contact defeats it, and nothing
  detects that the defeat has happened (residual 3).
- **Nobody checks it worked.** There is no EDM, so software is told the button's state
  and never told whether the contactor actually opened (residual 4).

### 1. `NoHardwareEstop` — inactive

Would apply to a machine with no independent power cut at all. Not this machine as of
2026-09-07. A snapshot in `SafetyState::SoftwareOnly` still raises it, which is why the
variant and its logic remain.

### 2. `EstopStateNotObservable` — inactive

Would apply to a machine where the button cuts power but no contact reaches a controller
input: the operator protected, the software blind — unable to refuse a re-arm into a
latched button, and unable to record in the evidence archive that a stop occurred. Not
this machine: the owner confirms it stays locked out until released.

### 6. `UnverifiedRotationFeedback`

The legacy report describes the drives as "Closed-Loop Servo / Stepper" without saying
which axis is which. If R is an open-loop stepper, a lost step is undetectable: the
placement angle recorded in the evidence archive is what was *commanded*, and no
following-error fault is possible on that axis — not "not yet implemented", but not
detectable at all.

This is modelled by `runtime_contract::AxisFeedback::OpenLoop` and by
`AxisProof::following_error` being `Option<f64>`, where `None` means *cannot be
determined*. Code that reads `None` as "no error" is claiming a capability the hardware
does not have. `AxisProof::following_error_is_observable()` exists so callers can tell
the two apart.

R is treated as open-loop until proven otherwise, because that assumption removes a
detection claim rather than inventing one.

## How residuals gate the machine

Residuals are not advisory. `runtime_contract::evaluate` returns
`Invalid(SafetyRefusal)` while any active residual is unacknowledged, and the
`SafeIdle -> Armed` guard in `machine_state::transition` refuses with
`GuardFailure::ResidualsUnacknowledged`. In practice: **production cannot start until a
named operator has been shown, and has accepted, that the only stop that does not run
through this software is a button someone has to press.** That acknowledgement is recorded in
`safety_state::ResidualAcknowledgement` with an operator ID and a wall-clock timestamp,
and it must cover every residual active at arm time — a partial acknowledgement does not
count.

This is not legal cover and it does not make the machine compliant with any standard.
It ensures the fact is not lost.

## Residual: vacuum seating is not verifiable per head (updated 2026-09-07 — sensor fitted)

> **Update.** An **SMC ZSE30A-01-N-L** digital vacuum switch has been purchased and is
> modelled in `pneumatic::VacuumSwitch`. The machine therefore now *has* pneumatic pick
> verification, which the legacy controller never had at all. **That closes the "no
> sensing" half of this residual and leaves the harder half open:** it is one switch on a
> shared manifold, so it still cannot attribute vacuum to a particular nozzle.
>
> The limitation is now enforced by the type system rather than by a comment:
> `SwitchVerdict::SeatedConfirmed` is reachable only at `PickBreadth::SingleHead`, and a
> test exhaustively pins that no phase or reading can produce a per-part verdict at
> multi-head breadth. Total vacuum loss remains reportable at any breadth, because a
> gross fault cannot be masked by pump capacity.
>
> What remains true, and is the reason this residual is not closed: **on a multi-head
> pick the switch may not deassert at all while a pad goes empty.** Single-head picking
> is still the only mode with sound per-part verification; the bottom camera remains the
> only per-part truth for multi-head.

### Original entry (2026-09-06)

Machine inspection confirmed **up to twelve heads** (eight populated), each with its own
vacuum and blow solenoid. But the vacuum *sensing* side has not been shown to be per-head:
the firmware exposes a single vacuum ADC reading, and the legacy tuning (`gdsj.txt`) is a
single seated/trip threshold pair (156/150), not one per nozzle.

If there is one shared vacuum sensor, then `pneumatic::VacuumInterlock` can prove that
*some* nozzle is seated but never *which*. The consequences:

- A multi-head pick cannot verify each part individually. A head that picked nothing
  could be masked by another head that picked successfully.
- `FaultCode::VacuumDrop` would identify the machine, not the offending nozzle, so the
  isolation the fault policy assumes is weaker than it appears.

**The masking mechanism, concretely.** Suppose all eight tubes feed one manifold with one
transducer, and heads 2–8 pick their parts and seal fully. If head 1 picks *nothing*, its
open nozzle is a leak — but a single small nozzle (an 0402-class tip) is a small leak, and
the pump's capacity can compensate it, holding the *total* manifold pressure below the
`150` trip threshold. The machine then believes all eight parts were picked, and head 1
places nothing, leaving an empty pad on the solder. This is a first-order quality defect
that the current single-threshold interlock is structurally unable to see.

**What to look for at the machine.** On the head carriage, near each nozzle: is there a
small board carrying a pressure sensor — a piezoresistive MPX-series part, or a 3-pin
analog / I2C digital sensor? Or do the tubes run straight to the `H103-DM` valves and
then to a single vacuum sensor on the chassis? The first means per-head sensing exists
and the interlock can be made per-head; the second confirms the shared-sensor hazard
above.

**Status: unresolved.** Until it is, no code may claim per-head seating verification, and
`pneumatic::PneumaticBank` documents this explicitly. Single-head-at-a-time picking is
the only mode with sound verification.

## Residual: gantry racking is prevented by construction, but not detected

The gantry's Y is driven by two servos. Commanding them differently twists the gantry and
damages the linear guides. This is now **unrepresentable**: `stepgen::GantryAxis` has a
single logical `Y`, and the board layer drives both Y1/Y2 step pins from it in one
register write, so "step Y1 only" cannot be expressed.

That prevents racking **by command**. It does not detect racking that occurs anyway — a
drive's fuse blowing, an encoder cable breaking, a belt slipping, or the mechanism
binding. Both Y servos carry encoders, so a runtime comparison of Y1 against Y2 feedback
is still required.

**The detection spec, once both encoders reach the MCU.** A supervisory task in RTIC at
a fixed period (on the order of 1 ms) computes

    Δ_rack = | CNT_Y1 − CNT_Y2 |

from the two hardware encoder counters. If Δ_rack exceeds a critical bound — on the
order of 0.5 mm of angular slip, converted to counts through the encoder resolution —
the firmware must stop **immediately** by de-asserting the drivers' Enable line, not by
merely ceasing to feed setpoints (a running step ISR would otherwise keep pulsing).
The threshold and the period are to be set from the mechanism's real stiffness and
encoder resolution, not guessed here.

~~**Status: unresolved.** Blocked on whether both Y encoders are wired back to the MCU.~~

⚠⚠ **Status hardened 2026-09-20: not merely blocked — *unachievable with the drives now
fitted*.** The `PS100` manual's `CN1` pin list (§4.4.4, page 21) gives the drive's only
encoder-related output as:

| pin | signal |
|---|---|
| `OZ+` 30 / `OZ−` 15 | 编码器 Z 相信号差分输出 — *encoder **Z-phase** differential output*, 3.5–4 V |

**There is no `A`/`B` phase output on this drive at all.** So the detection spec above —
`Δ_rack = |CNT_Y1 − CNT_Y2|` — cannot be computed by *any* controller fed from these drives,
new firmware or not. One pulse per motor revolution is ~10 mm of travel at a 10 mm lead; the
spec calls for a bound on the order of 0.5 mm. Z-phase alone is two orders of magnitude too
coarse.

⚠ This is a **downgrade in what was thought recoverable**, and it is recorded rather than
softened. The previous wording invited the reading that wiring the existing encoders through
would fix it. It would not. Closing this residual now requires **new hardware**, on one of
three paths:

1. Drives with an `A`/`B` encoder frequency-division output (most servo drives have one; this
   budget model does not).
2. **External encoders or linear scales** on the two `Y` axes, read by the controller
   directly — independent of the drives entirely.
3. A drive-level `RS485` poll of each `Y` axis's reported position (`CN1` carries `RSA` 26 /
   `RSB` 10, and §2.1 lists Modbus RTU). ⚠ **Partial at best**: a Modbus poll runs at tens of
   hertz, not the ~1 kHz the spec asks for, and would detect a slow divergence but not a fast
   one. Recorded as a possibility, not as a solution.

A racking condition is still detected only by software that is still working; the E-stop stops
the motors but cannot tell that the gantry racked.

## Standing rule for this repository

Per the project brief: **flag the standing safety residuals on every safety-relevant
code path.** Every such path in `smt-contract` carries a `⚠` note. If you are reviewing a
change and a `⚠` note has disappeared without a corresponding hardware change, that is a
defect.

The wording of the notes changed on 2026-09-07 and this is the rule that governs the
change. A note may be rewritten **only** to track a confirmed hardware fact, in a commit
that records the confirmation here first. It may never be softened, shortened away, or
dropped because the code got tidier. The specific rewrite that happened: notes claiming
"there is no hardware E-stop" were false once the button was confirmed, and a false safety
note is worse than none — it teaches reviewers to discount the `⚠`. They now say what is
true, which is that the E-stop needs a person and that everything automatic is still
software.


## Residual: neither controller enforces a travel limit (added 2026-09-12)

**How it was found.** Reading the vendor application, not the machine. Its soft limits are
a host-side comparison:

```text
ldfld   float64 Form1::c0D7jG9cDo        the X limit, from the config file
bge.un  ...                              if the target is past it
stfld   int32 Form1::clb7o45D8W <- 0      stop the motion
LDSTR   "X-超行程"                        "X overtravel"
MessageBox::Show
```

The move is blocked *before the datagram is built*. Then the part that matters: the
complete read set of those fields was traced, and **no command in any band ever sends a
limit to either board.** `D67xwAHpP`, which uploads 23 parameter datagrams, sends scales,
initial stop positions, speeds and accelerations — and not one limit.

**What that means.** The boards will accept any target they are given. The soft limit lives
entirely in whatever software is driving them. For twenty years that was the vendor's
program; if `smt_link::MachineLink` replaces it, the only thing between a wrong number and
a mechanical end stop is the comparison *this project* writes — with nothing behind it.

⚠ This is a distinct residual from the E-stop ones, and worse in one specific way: the
E-stop is at least an independent layer that works when software fails. Here there is no
second layer at all. A limit check that is skipped, mis-signed, or fed the wrong parameter
is not caught by anything.

**Status: Active, and not closable in software.** A host-side check is still mandatory —
this entry is a reason to write it carefully, not a reason to skip it. Closing it properly
needs either limit switches wired to the controllers or a controller that enforces its own
envelope, and this machine has neither fitted as far as we can see.

**One number that is not a limit, and reads like one.** Line 8 of the machine's config
holds four values and they are not one quantity:

| column | field | vendor label | value | meaning |
|---|---|---|---|---|
| 0 | `Xxc` | `X负限位` | −660 mm | negative travel limit |
| 1 | `Yxc` | (untitled, same group) | −430 mm | negative travel limit |
| 2 | `Zxc` | `最大行程` | 100 mm | **maximum stroke** — positive |
| 3 | `Axc` | `最大行程` | 30 | **maximum stroke** — positive |

Columns 0 and 1 confirm `LEGACY_X_LIMIT_MM` and `LEGACY_Y_LIMIT_MM`, which this repository
has carried since Phase 0 from an unrelated source. Columns 2 and 3 do **not** extend that
pattern — reading 100 as "the Z limit" gets both the sign and the meaning wrong. Line 7
(`初始停止位`) *is* uniform across all four axes; line 8 is not.


## Incident: the parameter upload moved the machine (2026-09-12)

**What happened.** The operator pressed the console's `保存设置` parameter-upload button.
The twenty-three datagrams went out. The nozzles then descended **more than 15 mm and were
still descending** when the operator intervened. The board was streaming `z,<pulses>,s`
decreasing by 40 per frame throughout.

**What was wrong in this repository.** `docs/udp-protocol.md` §10.20 and the console both
described the upload as *"does not move the machine by itself"*. That sentence was written
from the button's name — `保存设置`, "save settings" — and from the field name `zfw` behind
the three `51p`/`52p`/`53p` frames, which was read as *Z reset parameters*. Neither is
evidence about what a board does with a datagram. **A frame read as a parameter turned out
to behave like a command.**

**What changed.**

- The full sequence is no longer offered. `ParameterUpload::steps_without_z_reset()` returns
  the other twenty, and both the code and the console say those are **not proven inert** —
  only not implicated.
- `z,<pulses>,s` is parsed. ⚠ It had been landing in the undecoded-word bucket, so the one
  stream that measured how far down the nozzles had gone was being displayed as an
  unparsed word while they were going down. The console now shows Z in pulses on its face.
- The confirmation dialog states what happened, in the place where somebody is deciding
  whether to press it again.

**The residual this sharpens, and it is not a new one.** `NoControllerSideTravelLimit`
already said the boards accept any target and that only host software stands between a
wrong number and a mechanical end stop. This is that residual meeting a second one: we do
not know what most datagrams *do*. The combination is what made a 15 mm descent possible
from a button labelled "save settings", and no amount of care in the host's arithmetic
would have caught it — the host sent exactly what it meant to send.

⚠ **The general lesson, recorded because it will recur.** Decoding tells you what the vendor
*wrote*. The board's response to a datagram is a separate fact, and the only instrument that
measures it is the machine. Everything recovered from that binary is a hypothesis about
behaviour until the machine has been watched doing it — with the nozzles clear, the work
removed, and a hand on the E-stop, which is single-channel, unmonitored, unguarded, and
needs a person.

---

## 2026-09-13 — the boards report limit hits, and a stop that reaches both

Two findings from the vendor's inbound dispatch table, both safety-relevant, and they pull
in opposite directions. Recorded here **before** any `⚠` note elsewhere was touched, as this
file's own rule requires.

### A stop that reaches both boards: `106r`

Five inbound messages — `x+`, `x-`, `y+`, `y-` (`触发限位`, "limit triggered") and `jt`
(`飞达弹起保护`, feeder bounce protection) — all run the same handler, and it ends:

```text
"106r"  ->  :1000
"106r"  ->  :2000
```

**This is the first stop known to reach the head board.** Until today this project stated,
in the console, in `encode_gantry_jog_stop` and in `docs/OPERATOR-CONSOLE.md`, that the head
board had no known stop and the E-stop was the only thing that stopped both. That sentence
had become false, and this file's rule says a false safety note is worse than none — so the
notes are being changed to track it, with this entry as the record.

⚠ **What is not being claimed.** `106r` is read as a stop from *context*: the handler that
sends it is the one that fires when a limit trips. Nothing has been captured, and no vendor
string names it. It is added **alongside** `101n` / `102n`, never in place of them, and the
E-stop paragraph stays exactly as it is — the E-stop cuts the motor power path, and a
datagram cannot.

### The boards report limit hits — and this does **not** relax `NoControllerSideTravelLimit`

`x+` / `x-` / `y+` / `y-` name which end of which axis tripped, and they come **from** a
board. So a hardware limit layer exists that the IL alone could not show: micro-switches or
sensors, wired to a controller.

⚠ **The residual stands unchanged, and the distinction is the whole point.** What was
established (§10.16) is that no command in any parameter band carries a travel limit to
either board, and that the vendor's soft limits are a host-side `bge.un` evaluated before a
datagram is built. What is established today is that a board **reports** a limit hit. The
stop that follows is sent **by the host**, in response.

> Reporting is not enforcing. A board that says "I hit the limit" into a socket nobody is
> reading has enforced nothing.

Whether either board *also* stops itself on a limit is **not known** and cannot be read from
the host's binary at any effort. Until it is measured on the machine, the residual is exactly
as true as it was: if the host is wedged, crashed, or simply not listening, nothing in this
chain stops the axis.

⚠ And the chain is longer than it looks. A limit hit now depends on: the board emitting,
the network delivering, the host being alive, the host parsing, and the host sending `106r`
to both boards over two separate links — either of which can be down independently. Five
links, all of them software or network, standing where a wired limit input would be one.

### What this changes in the code

- `encode_soft_stop_all` and the console's STOP now send `106r` to **both** boards after the
  gantry's `101n` / `102n`.
- `Inbound::LimitTripped` is a typed message rather than an undecoded word, so a limit hit
  is visible on the console's face instead of as a letter in a list.
- No residual text is softened. `SafetyResidual::AS_BUILT` is unchanged.

---

## 2026-09-13 — an inbound datagram can start a production run

`KK` is not a status word. In the vendor's software it runs a 419-instruction body identical
to the `手动启动` button: the clamp cylinder, the blow disable, `1042r`, the Mark template and
flight-calibration loads, the caption changing to `暂停贴片`, and `10186k` / `10187q` /
`10185q`. A physical start button or a transfer-table signal, most likely.

⚠ **So this machine can begin placing without anybody clicking anything.** The vendor has a
guard — `未收到启动命令，当前操作无效` — so `KK` only acts when its software is already
primed. That guard lives in *their* `Form1`, in a program that is not running here.

### The invariant this establishes

> Nothing in this project turns an inbound datagram into an outbound one.

That was already true by construction — `parse_inbound` is a pure function of the bytes, and
commands originate in the planner and pass `smt_contract::degraded::admits`. It is now
**asserted in a test** rather than left as a property of the current layout, because `KK` is
the first message that makes the difference matter: a board that can ask the host to start is
harmless only as long as nothing answers.

⚠ This is the fifth vendor path found where something other than an operator's decision
reaches an actuator — after the purge-at-startup latch (§10.11) and the three handlers that
call `rM4IMQyT54` themselves (§10.25, §10.26). The pattern is consistent enough to be a
design property of that software rather than four accidents.

### What changed

- `Inbound::StartRequested`, decoded so it is **visible**.
- The console shows **START REQUESTED by the board (KK) — NOT acted on**, in the alarm
  colour. If that line lights up, something on the machine asked for a production run.
- A test pins that decoding it produces no outbound frame.

No residual text is softened and `SafetyResidual::AS_BUILT` is unchanged.

⚠ One practical note for the passive listening test: seeing `KK` on 6666 is **safe** with
this console, which sends nothing in response. It would not be safe with the vendor's
software running and primed.

---

## 2026-09-13 — the invariant that protects us is also why the machine misbehaves

Two findings on the same day pull the same design rule in opposite directions, and the
resolution is worth writing down before somebody "fixes" it.

**`KK`** is an inbound datagram that, in the vendor's software, starts a placement cycle. The
protection against it is structural: this project's receive thread holds a read-only socket
clone and a `Mutex<Live>`, no `MachineLink`, so it **cannot** send. Every arm of its match is
a field assignment. A test pins that decoding `KK` produces no outbound frame.

**`ok`** is an inbound datagram that, in the vendor's software, triggers the gantry parameter
push — `51…S` / `52…S`, the initial stop position, and the homing speeds (§10.37). The same
structure means we never send it, and a gantry that homes without knowing where to stop is
the likely result.

> The same rule that makes `KK` harmless is why `ok` goes unanswered.

### The resolution, and what it is not

⚠ **The rule stays.** The fix is not an inbound→outbound reflex with a whitelist of "safe"
messages, because the list would have had `ok` on it and `KK` off it on the strength of names
this project had misread twice that week — and because a board that can make this host
transmit is a board that can make it transmit *while nobody is watching*.

The push is an **explicit, operator-visible action** instead: the console's `ok-handshake
push` sequence, armed, confirmed, and logged like every other command. It costs a button
press after a reset. What it buys is that every datagram this software emits is still
traceable to a person.

⚠ If that ever becomes automatic — and there is a real argument for it, since the vendor did
it automatically for years — it must be a deliberate change with this entry cited, not a
convenience added because pressing the button got tiresome. The asymmetry is the point: a
missed push makes the machine behave badly, and a wrong reflex makes it move on its own.

### What changed

Nothing in the residual register. `SafetyResidual::AS_BUILT` is unchanged. This is a design
note about a tension between two correct things, recorded where the next person will look.

## 2026-09-19 — the two Y motors counter-rotate, and what that costs the racking argument

The owner refitted the old servos (`HARDWARE-FINDINGS.md` §3f) and reports that **the two `Y`
motors each turn opposite to the other**, and asks whether the drives are direction-specific
and were wired the wrong way round. Two safety-relevant things come out of that question.

### ⚠⚠ Never reverse a closed-loop servo by swapping two motor phases

It is the obvious fix and it is the wrong one. Swapping two of `U`/`V`/`W` inverts the power
stage without inverting the encoder, so the position loop becomes **positive feedback**: the
drive sees the error grow, pushes harder in the direction that grows it, and the axis either
runs away or alarms instantly. On this gantry a runaway `Y` is the racking case below, at
full torque.

Direction is changed by the drive's own rotation-direction parameter, or by the `DIR`/`SIGN`
signal. Nowhere else. Recorded here rather than only in the hardware notes because the
failure it prevents is a moving-machine one.

✓✓✓ **Confirmed 2026-09-20, in the manufacturer's own words.** The owner supplied the actual
`PS100` drive manual. §4.1.2 (page 12):

> 电机输出 U、V、W 相序，必须和驱动器相应端子一一对应，接错电机可能不转或者飞车。不能用调换三相端子的方法
> 来使电机反转，这一点与异步电机不同。
>
> *“The motor's `U`, `V`, `W` phase sequence must correspond one-to-one with the drive's
> terminals. Wiring it wrong may cause the motor not to turn, or to run away. You cannot use
> the method of swapping two of the three phase terminals to reverse the motor — this is
> different from an induction motor.”*

This was reasoned from first principles before the manual existed for this project to check
it against; it now has a citation. “Not turn, or run away” is also the drive's own alarm-4
language (`位置超差`, *position excess deviation*) — see `HARDWARE-FINDINGS.md` §3f — for the
exact scenario *"main power and pulses applied, motor does not turn or reverses,"* which is
this machine's own symptom in the manual's own words.

✓✓ **The documented, correct way to reverse a direction now has a name.** `PA15`
(指令脉冲方向取反, *command pulse direction invert*), range 0–1, default 0. This is the
parameter this entry meant by “the drive's own rotation-direction parameter” before the
manual gave it a number. If the `Y` hand-turn test below still finds a direction wrong after
the couplings are re-closed, `PA15` is the fix — never a wire.

### ⚠⚠ Nor by swapping the encoder's data pair — it is the same hazard from the other side

Asked, the same day, whether the **encoder** wires could be swapped on one motor instead. No,
and for the same reason inverted: swapping `A+` with `A−` reverses the count the drive sees
**without** reversing the power stage, so the position loop becomes positive feedback exactly
as a phase swap does. One inverts power without feedback; the other inverts feedback without
power; both arrive at a runaway or an instant alarm.

Two further costs specific to the encoder side, neither of which the phase case has:

- **Commutation.** If these motors carry an incremental encoder with `U`/`V`/`W` commutation
  lines, those lines tell the drive **where the rotor is** so it can energise the right
  winding. Scrambled, the drive energises the wrong ones: the motor buzzes, heats and does
  not turn — which is indistinguishable from the `X` symptom now under investigation, and
  would mask it. If instead the encoder is serial/absolute, there is no direction to swap at
  all and inverting the data pair merely kills the link.
- **The encoder is inside the motor.** The connector carries `+5 V`. A wrong pairing can put
  it on a data line or short the supply, and the encoder board is in the motor housing — so
  the failure mode is a **replacement motor**, from a stock of three.

⚠ The encoder type on `60E7L-M01330` was **not recorded in this repository** and was not
guessed: a 4–6 conductor cable is serial, a 10–15 conductor one is incremental with
commutation. Counting them was named as the prerequisite to discussing this at all.

✓ **Counted, 2026-09-19: four conductors — red, black, blue, yellow.** So `+5 V`, `0 V` and a
differential data pair: a **serial** encoder. Two consequences, in opposite directions:

- ⚠⚠ **The refusal gets stronger.** On a serial encoder there is no `A`/`B` channel in the
  cable to invert — direction lives inside the protocol. Swapping blue and yellow reverses
  the differential pair's polarity, which reverses nothing and instead **drops the encoder
  link**, giving an encoder-communication alarm. The proposal is not merely inadvisable here;
  it cannot do what it was meant to do.
- ✓ **One of the stated hazards does not apply, and that is recorded rather than left
  standing.** The commutation warning above was conditional on an incremental encoder with
  `U`/`V`/`W` lines. A serial encoder has none, so that specific risk is **absent on these
  motors**. The positive-feedback hazard and the `+5 V` damage risk are unaffected. A hazard
  note that has become false is worse than none — the same rule that governs the ⚠ notes
  elsewhere in this file governs this one.

⚠ **A new lead, deliberately not promoted to first place.** An encoder-communication fault is
a common alarm on a serial link and its commonest cause is a **half-seated connector** — one
weak contact on a four-wire differential pair is enough. That makes re-seating the `X`
encoder connector at both ends a five-second check worth doing *before* the alarm reset that
§3f already asks for. It is not the leading hypothesis: the owner reports the alarm appearing
**on command**, and an encoder-link fault normally announces itself **at power-up**. Which of
those two it is remains the open question the video could not settle.

**Recorded because it was proposed and declined, not because it was done.** Every legitimate
way to change direction — the drive's rotation parameter, or the `DIR`/`SIGN` signal — is
reversible, readable by the next person, and leaves the motor's own wiring standard. A motor
with re-ordered encoder conductors is a motor nobody can diagnose later, which is the physical
form of the fabricated calibration this project refuses elsewhere.

### ⚠ Counter-rotation may be correct — and the commissioning check assumes it might be

§3 records the gantry as **ball-screw driven, one screw per side** (confirmed 2026-09-18).
Mirrored motor mounts are ordinary on such a gantry, and they make straight travel require
the two shafts to turn **opposite** ways. So the observation is not by itself a miswire, and
"make both turn the same way" would be the change that causes racking rather than the one
that cures it.

The direction check therefore runs with **both `Y` couplings open**: hand-turn each screw with
power off and record which way that side of the gantry travels; then command forward and
watch each free shaft; reverse only a motor that disagrees with its own side, by parameter.
Couplings stay open until all three steps agree.

### ⚠⚠ What this costs the "prevented by construction" claim above

The racking residual states that racking is unrepresentable **by command**, because
`stepgen::GantryAxis` has a single logical `Y` and one register write drives both step pins.
That argument is sound about *pulses* and it silently assumes something it does not check:
**that both drives translate an identical pulse train into identical motion.** They need not.
A rotation-direction parameter, or an electronic gear ratio, set differently on the two `Y`
drives turns one commanded step into equal and opposite motion — racking, from a command the
construction argument proves cannot rack.

⚠ This does **not** soften the existing entry; it narrows what that entry was ever proving.
The construction guarantee covers the host and the step generator. It does not reach into the
drives, and on this machine the drives are configured by hand, by a person, with no readback
this software performs. `CLAUDE.md` already requires `Y1` and `Y2` to carry **identical**
`P1-44`/`P1-45`; this entry records *why* that is a safety requirement and not a tidiness one,
and extends it to the direction parameter.

**Status: unresolved, and now two-part.** Detection still waits on both `Y` encoders reaching
the MCU. Prevention now additionally requires that the two `Y` drives' direction and gear
parameters be **read back and compared**, by a person, and recorded — there is no automatic
check, and the E-stop stops the motors without knowing the gantry racked.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-09-19 (later) — the drives report the counter-rotation, and a clip that may show racking

A 5.29 s video of the three drive faces during an **XY home** (`HARDWARE-FINDINGS.md` §3f).
Two things in it belong here rather than only in the hardware notes.

### ⚠⚠ Both Y motors ran without stopping for the whole clip

Neither stops. If the couplings were **open** — which this project has been asking for — that
is expected and harmless: the gantry does not move, the home sensor never sees it, and a free
motor spins until told otherwise. If they were **closed**, the gantry was **racked for five
seconds** by two motors pulling against each other at full torque.

⚠ And nothing would have said so. The racking entry above records that detection waits on both
Y encoders reaching the MCU; until then a racking event produces **no alarm, no stop and no
log** — only wear. This is the first occasion on which that residual has had a plausible live
instance rather than a hypothetical one, which is why it is recorded as an entry and not as a
note. The owner was asked the coupling question **first**, ahead of the diagnosis, because one
of the two answers calls for stopping rather than for more measurement.

~~**Unresolved at the time of writing.**~~ ✓ **Answered 2026-09-19, benignly:** *"I opened the
coupling screw and the servo is not connected to the ball screw."* The couplings were
**open**. No racking occurred, nothing was loaded, and the constant 190 for the full clip is
explained exactly as the harmless reading predicted — a free motor, a stationary gantry, and a
home sensor that never sees anything to stop for.

⚠ The residual itself is untouched by this. What was tested here was one occasion, not the
mechanism: racking is still undetectable on this machine, and the next time the couplings are
closed the same absence of alarm, stop and log applies. The entry stays because the *hazard*
stays; only this instance of it was ruled out.

✓ The owner also independently confirmed the minus sign on the lower drive by eye, so the
counter-rotation now rests on two independent readings rather than on frame extraction alone.

### ✓ The gear halves of the parameter concern match; the direction halves do not

The entry above warned that "prevented by construction" assumes **both drives translate an
identical pulse train into identical motion**, and named the direction parameter and the
electronic gear ratio as the two ways that assumption can fail unseen. The video speaks to
both:

- Both Y drives display the **same live magnitude** (`190`, jittering `189`/`191` frame to
  frame, so a measurement and not a stored value). Equal readings under one shared pulse
  train mean the **electronic gear ratios agree** — unequal ratios would show as unequal
  numbers. ✓ That half of the concern is evidenced.
- The lower drive shows a **minus sign** the upper does not. ✓ That half is confirmed present,
  by the drives' own monitors rather than by eye.

⚠ **This narrows the concern; it does not close it.** Equal displayed magnitude is *evidence*
that the ratios agree, not a **readback of `P1-44`/`P1-45`** — a different pair of values that
happened to produce the same output at this one speed would look identical here. The
requirement stated above stands unchanged: the two Y drives' direction and gear parameters are
to be **read back and compared by a person, and recorded**. Nothing about this video performs
that check.

⚠ Nor does it say the counter-rotation is a fault. Mirrored mounts on a two-screw gantry make
opposite shaft rotation **correct**, and the zero-risk hand-turn test remains the only thing
that settles it. Both couplings stay open until it is done.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.


## 2026-09-19 (later still) — the direction check, and the one hazard in re-coupling

With the couplings open (confirmed above), the per-side direction check is free of risk and
is written here as three steps, because the step that follows it is not free of risk.

**The check.** Standing in one fixed place and not moving between steps, so that both
observations share a world frame:

1. Command `XY home` with the couplings still open. For each `Y` motor, note whether the top
   of its shaft rolls **toward** the observer or **away**.
2. Power off. Turn each `Y` ball screw by hand until that side of the gantry travels **toward
   home**. Note, from the same standpoint, whether the top of the screw rolled toward or away.
3. Compare **per side**. Agreement means that axis is correct; disagreement means that one
   drive's direction parameter is inverted. Either, neither or both may be wrong, which is why
   the sides are judged separately.

✓ Framing it per side sidesteps the mirrored-mount question entirely: each axis is judged in
its own frame against its own screw, and no assumption about the gantry's geometry is needed.

### ⚠⚠ The hazard is the first home **after** re-coupling

If both directions turn out inverted, a home command drives the gantry **away** from the home
sensor and runs it to the end of its travel. `NoControllerSideTravelLimit` — the residual
recorded above, that **neither controller enforces a travel limit** — means nothing in
software stops that. Nor does anything else: the E-stop is the only thing that stops this
machine, it is single-channel, and it needs a person with a hand on it.

**So the first home commanded with the couplings closed is done with a hand on the E-stop.**
Not as a precaution about this particular fault, but because it is the only stopping mechanism
this machine has, and a wrong direction is exactly the case it exists for.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.


## 2026-09-26 — two confirmed hardware changes, and the drive that can be enabled from a keypad

Two owner statements at the bench, both confirmed hardware changes, recorded here first as the
standing rule requires. They are then carried into `docs/HARDWARE-FINDINGS.md` and `CLAUDE.md`,
in that order.

### Change 1 — the gantry drives are `PS100`, not Delta

The owner replaced the drives again, this time buying **from the machine's own factory**:
*"شبیه همون قبلی‌ها از خود کارخونه خریدم"* — the same family as the originals. The fitted
drives are therefore `PS100`, not `ASD-A2-0421-F`.

**This retires the `-F` blocker.** The Delta units could not accept a pulse train by any means
(PR #17's headline finding, four independent manual citations). A `PS100` accepts pulses on
`PULS±`/`SIGN±`, which is what the vendor gantry board emits. The finding was correct about the
Delta hardware and is now moot because that hardware is not fitted.

⚠ **It also retires nothing about safety.** The `PS100` has **no `STO`** — no safety function
at all. The earlier record noted that no drive this machine can use adds one; that remains
exactly true, by a different route. The Delta `A2-E`'s "STO certification application is in
progress" is no longer even a hypothetical here.

### Change 2 — the `ZMC304X-1` is out; the vendor board drives the gantry again

Owner: *"ZMC رو خارج کردم وصلش کردم به برد کارخونه"* — the ZMC motion controller has been
removed and the drives wired back to the original vendor gantry board at `192.168.1.116:1000`.

⚠ **The 5 V damage threshold recorded in `docs/MOTION-CONTROLLER-SELECTION.md` §4.4.3 does not
go away with the ZMC.** `PS100`'s `PULS±`/`SIGN±` inputs are destroyed above 5 V. The question
"what does the vendor board emit at its pulse headers, 5 V or 24 V?" was open before the ZMC
was fitted and is open now, and it is now being answered by connecting rather than by
measuring. That is a one-way test.

### ⚠⚠ New residual: the drive can be enabled without the machine's consent

`PA53` (`伺服强制使能`, PS100 manual p. 63) takes the value `1` = **software force enable**.
Set it, and the drive energises its motor from its own keypad, ignoring the `SON` input on
`DI1` entirely.

This is genuinely useful for the diagnosis in front of us — it separates "the drive is not
enabled" from "the pulses do not arrive" in one step. It is also a way to put torque on a
gantry axis **with no host, no board, and no interlock in the path**, from a panel on the
electrical cabinet.

The standing residuals are what make that consequential, and none of them has moved:

- safety wiring is **single channel**
- there is **no external device monitoring**
- there is **no guard interlock**
- **the E-stop needs a person** — nothing stops this machine automatically except software
  that may itself have failed, and with `PA53 = 1` there is no software in the path at all

⚠ And `NoControllerSideTravelLimit` still holds: **neither controller enforces a travel
limit**. `PA20` (`驱动禁止输入无效`) ships at `1`, which means the drive's own `CWL`/`CCWL`
limit inputs are **ignored by default**. So on an as-shipped `PS100`, hardware travel limits are
disabled at both ends of the chain — at the controller because it has none, and at the drive
because the factory default switches them off.

**So: `PA53 = 1` is a bench test done with a hand on the E-stop, and set back to `0` before the
machine is used.** It is written here rather than only in the diagnostic notes because a
parameter that energises a servo outside every interlock belongs in the safety record.

### ⚠ Racking, restated against the parameter that now carries it

`docs/HARDWARE-FINDINGS.md` §3 records that **nothing on this machine detects racking**. On
the `PS100` the scale factor lives in `PA11` (`电机每旋转1圈的指令脉冲数`, default `10000`), or
in `PA12`/`PA13` when `PA11 = 0`.

⚠⚠ **`Y1` and `Y2` must carry byte-identical values for whichever of those is in use.** A
mismatch twists the gantry, and no sensor, no controller and no drive on this machine will
report it. This is the same requirement previously written against Delta's `P1-44`/`P1-45`;
only the parameter numbers changed.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.

⚠ The `PA53` note above is a **new hazard note**, not a new residual — it describes a way to
bypass the interlocks that already do not exist, rather than a new gap in the register.


## 2026-09-26 (later) — the `-F` → `-L` exchange, and the racking gain that needs a second decision

Owner, same day as the `PS100` purchase above: *"بله دارم `-F` رو با `-L` تعویض می‌کنم"* — the
three `ASD-A2-0421-F` drives are being exchanged for `-L`. ⚠ Recorded as a **decision in
progress**, not as fitted hardware: nothing has arrived, and `HARDWARE-FINDINGS.md` §8.1 still
describes `PS100` drives on the machine.

The exchange itself is not in question — an `-F` has no pulse input and cannot be commanded by
anything this machine has. It is recorded here for what it does, and does not, do to the
safety register.

### ⚠⚠ The racking argument for Delta is currently void, and it is void because of a change made this week

`HARDWARE-FINDINGS.md` §7 argued Path A (Delta) on one genuinely safety-relevant ground:

> If the Delta `A2` `CN1` carries a line-driver encoder output (`OA`/`/OA`, `OB`/`/OB`,
> `OZ`/`/OZ`), Path A can close that residual — the two Y encoder outputs go to two of the
> `ZMC`'s `EA±`/`EB±`/`EZ±` inputs, and the host compares them every cycle.

**That sentence has a dependency in it that is no longer satisfied.** The encoder inputs it
names belong to the `ZMC304X-1` — `MOTION-CONTROLLER-SELECTION.md` §11 records them at DB26
pins 4/5/6 (`EA−`/`EB−`/`EZ−`) and 17/18/19 (`EA+`/`EB+`/`EZ+`). The `ZMC` was **removed on
2026-09-26** and the drives wired back to the vendor gantry board, which has **no encoder
inputs of any kind**.

So on the machine as it now stands, a `-L` drive's `OA`/`OB`/`OZ` outputs have **nowhere to
go**. Buying `-L` does not close the racking residual; it makes closing it *possible again*,
and only if the `ZMC` comes back into the loop.

⚠ **This is stated so it is not discovered after the money is spent.** The exchange is correct
on its own merits. The safety gain that §7 put first among three is contingent on a second
decision that has not been taken, and as of today has been taken the other way.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.

⚠⚠ **Racking remains undetected**, and remains undetectable on the present topology whichever
drive is fitted. `Y1` and `Y2` must carry identical gear ratios — `P1-44`/`P1-45` on a Delta
`-L`, `PA11` (or `PA12`/`PA13`) on a `PS100`. Nothing on this machine reports a mismatch.

### ⚠ Two hazards that arrive with the `-L` and not with the `PS100`

Both are recorded in `HARDWARE-FINDINGS.md` §3 already; they are repeated here because they
are live again the moment a Delta drive is powered:

- **`DI6 (32)` `NL`, `DI7 (31)` `PL`, `DI8 (30)` `EMGS` are contact-B** — an *open* input is an
  alarm (MANUAL p. 3-39, p. 5-2). On this machine the limit switches are read by the gantry
  board, not the drive, so all three float. Either tie them to `COM− (45)` or set
  `P2-15 = P2-16 = P2-17 = 0`.
- ⚠⚠ **Zeroing `P2-17` switches off the drive's own `EMGS` input.** That is not a safety
  downgrade *here* only because this machine never used it — the E-stop cuts the motor power
  path ahead of the drive. It is still a **recorded decision**, not a commissioning shortcut,
  and it means a drive that has an emergency-stop input is being fitted with that input
  disabled.

### ⚠ And one measurement is now blocking that was merely open

`HARDWARE-FINDINGS.md` §8.1 notes the 5 V question was answered by connecting rather than by
measuring, for the `PS100`. For a Delta `-L` the same unmeasured number decides the wiring:
`PULL HI` is drawn from 24 V throughout the manual, and the spec table's "24V (Max.)" is a
maximum, not a requirement. **What the vendor board emits at its pulse headers must be
measured before the Delta drives are wired**, not after.


## 2026-09-26 (third) — the encoder-output pins are known; the topology gap is not closed

The owner supplied Delta's own ASDA-A2 catalogue (`DELTA_IA-ASDA_ASDA-A2_C_EN_20230214.pdf`,
72 pp., 2023). Its **Position (PT) Control Mode** wiring diagram, p. 31, carries the complete
`CN1` pin block — including the encoder pulse outputs this project has been unable to cite:

`OA 21` / `/OA 22`, `OB 25` / `/OB 23`, `OZ 50` / `/OZ 24`, `OCZ 48`, `GND 13`.

The same block appears identically on pp. 32, 34 and 35 (PR, S and T control modes), so it is
four independent renderings, not one.

✓ **That closes the *citation* half of the question `HARDWARE-FINDINGS.md` §7 left open.** The
line-driver encoder output exists on `CN1` and its pins are now known.

⚠⚠ **It does not close the residual, and nothing here should be read as closing it.** §9.1
records why: the mechanism §7 proposed routes those outputs into the **`ZMC`'s**
`EA±`/`EB±`/`EZ±` inputs, and the `ZMC` was removed from this machine on 2026-09-26. The vendor
gantry board has no encoder inputs. Knowing the pin numbers changes what could be wired if the
topology changed; it changes nothing about the machine as it stands.

**Racking remains undetected.** `Y1` and `Y2` must carry identical gear ratios — `P1-44` /
`P1-45` on a Delta, `PA11` (or `PA12`/`PA13`) on a `PS100` — and nothing on this machine
reports a mismatch.

### ⚠⚠ A wiring contradiction found in the same read, and it can destroy an encoder

`HARDWARE-FINDINGS.md` §3 has carried a `CN2` encoder pin table since 2026-09-18, cited to
"MANUAL p. 3-10". The catalogue contradicts it on three of five pins:

| signal | this repo's table (since 2026-09-18) | Delta catalogue pp. 31–35 |
|---|---|---|
| `T+` | pin 1 | **pin 5** |
| `T−` | pin 4 | pin 4 ✓ |
| `+5V` | pin 7 | **pins 14, 16** |
| `GND` | pin 8 | **pins 13, 15** |
| shield | pin 9 | (pins 7 and 9 shown unused) |

⚠⚠ **Wiring `+5V` to the wrong pin destroys the motor's encoder**, and an encoder costs more
than the drive. The repo table is corrected to the catalogue in `HARDWARE-FINDINGS.md` §10.2,
with both readings kept side by side rather than one quietly overwritten — a pin table that
changed without explanation is exactly the kind of note the standing rule exists to prevent.

⚠ **No `CN2` connector is to be hand-soldered on this machine.** Delta lists a ready-made
incremental encoder cable for this motor (`ASD-ABEN0003` / `0005`, catalogue p. 61), and buying
it removes the contradiction from the critical path entirely.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.


## 2026-09-26 (fourth) — motion moves to the `ZMC`, and that makes one residual closable

Owner: *"برد کارخونه رو دیگه مهم نیست چون می‌خوایم فرمان رو به `ZMC` بسپریم"* — the vendor gantry
board no longer matters, because the command is going to the `ZMC`. ⚠ Recorded as a **stated
direction**, not as fitted hardware: the `ZMC304X-1` was removed from this machine earlier the
same day (`HARDWARE-FINDINGS.md` §8.1) and has not been refitted.

### ✓✓ This is the second decision §9.1 said racking detection was waiting on

§9.1 recorded that a Delta `-L`'s `OA`/`OB`/`OZ` outputs had **nowhere to land**, because the
vendor gantry board has no encoder inputs and the `ZMC` had been removed. It said the exchange
*"restores the possibility of closing that residual, conditional on a second decision that has
not been taken."*

**This is that decision.** With the `ZMC` carrying motion:

- Delta `CN1` `OA 21` / `/OA 22`, `OB 25` / `/OB 23`, `OZ 50` / `/OZ 24` (§10.1)
- into `ZMC` DB26 `EA±` / `EB±` / `EZ±` — pins 4/5/6 and 17/18/19
  (`MOTION-CONTROLLER-SELECTION.md` §11)
- host compares `Y1` against `Y2` every cycle

⚠ **Still a plan, not a protection.** Nothing is wired, nothing is written, and no comparison
threshold has been chosen. `SafetyResidual::AS_BUILT` is **unchanged** and racking is **still
undetected today**. What has changed is that the path from here to closing it is now made of
purchases and code rather than of a topology that forbids it.

⚠ And it holds **only with the Delta**. A `PS100` returns `OZ±` only — one pulse per
revolution, ≈10 mm of travel at a 10 mm lead against a bound near 0.5 mm. On the `PS100` the
residual stays structurally unclosable whatever the controller.

### ✓ A second residual becomes closable at the same time

`NoControllerSideTravelLimit` records that **neither controller enforces a travel limit**, and
§8.1 added that `PA20`/`P2-15..17` defaults switch off the drive's own limit inputs too, so
limits are absent at both ends of the chain.

The `ZMC304X-1` has **`IN0`–`IN23`, 24 general inputs** (`MOTION-CONTROLLER-SELECTION.md` §5).
X, Y1 and Y2 need at most nine between them (home + two limits each). **The inputs exist.**

⚠ Again: exist, not wired, not read, not acted on. The residual stands until a limit actually
stops an axis.

### ⚠⚠ What the vendor board is still doing while it "no longer matters"

`CLAUDE.md`'s controller table gives the gantry board at `192.168.1.116:1000` five jobs:
**X, Y, the feeders, the conveyor and its clamp, and the vacuum pump.** Motion is one of five.

`smt-contract/src/migration.rs` records **80 feeder positions** (`fdsj.txt`), not twelve. The
`ZMC304X-1` has **12 general outputs** (`OUT0`–`OUT11`), plus per-axis outputs the manual says
are for drive enable only (*"轴内输出只能做使能"*).

**80 feeders, 3 conveyor rails, 1 clamp cylinder and 1 vacuum pump do not fit into 12 outputs.**

⚠ This is raised as a question, not treated as an objection to the decision: for **motion**,
moving to the `ZMC` is well-supported and unlocks both items above. But "the vendor board no
longer matters" cannot be true of the whole machine unless something else drives the feeders,
and nothing in this repo identifies what that would be. Until it is answered, the gantry board
stays in the safety picture — including the standing note that **a stop commanded over one link
does not reach the other board; only the E-stop stops both.**

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.
Racking is undetected. Travel limits are unenforced at both ends.


## 2026-09-26 (fifth) — the split is settled, and a stop now has three places to reach

Owner: *"فیدرها و مکش‌ها قرار شد روی برد کارخونه بمونه، فقط گانتری و محورها بیاد روی `MC`"* —
the feeders and the vacuum stay on the vendor gantry board; only the gantry and its axes move
to the motion controller.

✓ **This closes the open question in `HARDWARE-FINDINGS.md` §11.4.** The 80-feeder / 12-output
arithmetic does not arise: the feeders were never going to the `ZMC`. The machine becomes a
**three-controller** machine, deliberately, with each controller keeping what it is suited to.

### ⚠⚠ The stop residual hardens: two links become three

`CLAUDE.md` has carried this since 2026-09-13:

> ⚠ It also means a stop commanded over one link **does not reach the other board**; only the
> E-stop stops both.

That note is now **more true, and it is rewritten to say so** — the direction the standing rule
permits, on a confirmed change, and never softened:

| controller | link | owns |
|---|---|---|
| `ZMC304X-1` | its own link | **X, Y1, Y2** |
| vendor gantry board | `192.168.1.116:1000` | feeders, conveyor + clamp, vacuum pump, rail width |
| vendor head board | `192.168.2.116:2000` | 12 Z lifts, 12 rotations, 24 valves, purge |

**A stop must now reach three independent controllers over three independent links, and only
the E-stop reaches all three.** Any software stop that fails to fan out to all three leaves
part of the machine running — and the part that keeps the *gantry* moving is now a different
device from the part that keeps a *nozzle* down on a board.

⚠ `smt-contract`'s arm gate and `degraded.rs` admission check are per-command, not per-link.
Nothing in the contract layer currently models "a stop was accepted by two of three
controllers". That is a gap to close in code, and it is recorded here rather than assumed.

### ⚠⚠ New hazard: two pulse sources on one drive input

This is a rewiring hazard specific to this week, and it destroys hardware silently.

On 2026-09-26 the drives were wired **back to the vendor gantry board** (§8.1). That board's
X / Y1 / Y2 pulse headers are still there, still driven by firmware that still believes it owns
three axes, and `udp-protocol.md` records live datagrams that command them.

When the `ZMC` is wired to the same drives, **the vendor board's pulse wiring must be removed
first, not left connected.** `MOTION-CONTROLLER-SELECTION.md` §10 already states the electrical
case: *two line drivers on one differential pair is an electrical fault.*

⚠ And the failure is not only electrical. A stale code path, the vendor Windows application, or
a hand-typed datagram to `:1000` would command an axis the `ZMC` is also commanding. **Both the
old pulse bundles and the new must be labelled with their axis** — §3d already records that the
control cables were cut and that unlabelled bundles make X / Y1 / Y2 indistinguishable.

**Disconnect, label, then wire.** Not wire, then disconnect.

### ✓ What this decision makes reachable, restated honestly

Unchanged from the fourth entry today: with the `ZMC` carrying motion and Delta `-L` drives
fitted, **racking detection becomes reachable** (`OA`/`OB`/`OZ` → `EA±`/`EB±`/`EZ±`) and
**controller-side travel limits become reachable** (`IN0`–`IN23`).

⚠⚠ Both remain **plans**. Nothing is wired, no threshold is chosen, no limit is read. Racking
is undetected today and travel limits are unenforced at both ends of the chain.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.

⚠ The three-link stop note above is a **hardening of an existing hazard note**, not a new
residual — the hazard was already recorded for two links and the change made it worse.


## 2026-09-26 (sixth) — the 5 V measurement was taken, and it read 5 V

Owner: *"اینو وصل کردم دیگه ۵ ولت بود"* — measured, it was 5 V, and it is connected.

⚠ **Recorded against the measurement this repo named as blocking twice in the preceding
exchange** (§11.3 and §12.3 item 1): *meter on DC, `ZMC` DB26 pin 23 (`PUL+`) to pin 24
(`GND`)*. Stated explicitly so it is falsifiable — if the reading was taken on the **vendor
gantry board's** pulse headers instead, this entry is about the wrong port and the note below
does not apply. The owner has been asked which.

### ✓✓ What this closes, if it is the `ZMC`

The pulse-path voltage moves from **two documents** to **a measurement on this unit**:

| source | says |
|---|---|
| `ZMC` manual §2.2.8.2 | 5 V, internal supply, differential `PUL±`/`DIR±` |
| the seller, asked directly | `5V的` |
| **the owner's meter, 2026-09-26** | **5 V** ✓ |

✓ That is the level Delta's line-driver input requires — its option box prints *"It requires 5V
power supply only. **Never apply a 24V power supply**"* — and it is also the level a `PS100`
survives, whose `PULS±`/`SIGN±` are destroyed above 5 V
(`MOTION-CONTROLLER-SELECTION.md` §4.4.3).

**No level converter is needed on the pulse path.** That was the last electrical unknown
standing between this project and a wired gantry, and it is now closed by measurement rather
than by inference.

### ⚠⚠ What is NOT closed by it, and is the more urgent question

**A voltage measurement says nothing about what is connected to what.** Three things this
repo flagged in the last two entries remain open and at least one is time-critical:

1. ⚠⚠ **Was the vendor board's pulse wiring removed first?** §12.1 records the hazard: the
   drives were wired back to the vendor gantry board on 2026-09-26, that board's X / Y1 / Y2
   pulse headers are still live, and its firmware still believes it owns three axes. **Two line
   drivers on one differential pair is an electrical fault**
   (`MOTION-CONTROLLER-SELECTION.md` §10), and a stale datagram to `:1000` would command an
   axis the `ZMC` is also commanding. If both are connected now, that is a fault already in
   place, not a future risk.
2. ⚠ **Which drives are on the other end?** The Delta `-L` units are on exchange and have not
   arrived (§9). The `PS100`s are what is fitted (§8.1). The scale parameter differs —
   `PA11` on a `PS100`, `P1-44`/`P1-45` on a Delta — and so does everything in §12.4's wire
   list, which is written for the Delta `CN1`.
3. ⚠⚠ **`DI1 SON` / the enable line.** §12.4 records that **whether the `ZMC`'s outputs are
   NPN or PNP is not recorded anywhere in this repo**, and warns against hardwiring pin 9 to
   `COM− 45` to get moving — that permanently energises a gantry servo with no controller in
   the path, on a machine with no controller-side travel limits and an E-stop that needs a
   person.

### ⚠⚠ And before the first motion command

Nothing about a correct pulse voltage makes a first move safe. Still true, all of it:

- **Both `Y` couplings stay open** until the per-side direction check of the 2026-09-19 entry
  is done. A wrong direction drives the gantry away from home and into the end of its travel,
  and `NoControllerSideTravelLimit` means nothing in software stops it.
- **`P1-44`/`P1-45` (or `PA11`) byte-identical on `Y1` and `Y2`.** Nothing detects racking.
- **A hand on the E-stop** for the first home with couplings closed. It is the only stopping
  mechanism this machine has, it is single-channel, and it needs a person.

### What changed

Nothing in the register. `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety
wiring, no external device monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-16 — the PowerShell operator UI (`webui-server.ps1`) made safe to start

**Hardware observed.** A ZMotion ZMC answers at `192.168.0.11` on the PC's first LAN card
(found 2026-10-05), behind the same switch as the gantry board `192.168.1.116`; the head board
`192.168.2.116` is on a second card. So the `ZMC` is refitted, as §11/§12 planned. Its exact
model is not confirmed here (`autorun.bas` says `ZMC303X`, this repo says `ZMC304X-1`).

**What the UI did before this entry** (commit `a8d6d06` and its uncommitted follow-up, written
by another tool): on start it ran `STOPTASK 0`, linked Y2 to Y1 with `CONNECT(-1,1)` and
`AXIS_MODE=2` ("never drops on limits/alarms"), and set `WDOG=1` — drives energised with
nobody arming. It started `armed = true`, sent CORS `*`, re-applied the link on its own if it
dropped, let Z / R / valves / feeders / conveyor run unarmed, called "set datum" a home and
persisted `homed: true`, stopped only axes 0/1, lowered a nozzle while the gantry was still
travelling, and wrote invented nozzle calibration marked `calibrated` / `certified_0201`.
`autorun.bas` (for the controller's ROM) also linked Y2 and set `WDOG=1` at power-up.

### What changed
- Drives are enabled only by the operator's **Arm**, and arming is **refused** until
  `machine-state.json` carries `gantry.y2_direction_verified = true` (the §3f hand-turn test).
  `AXIS_MODE(2)` is reset to 0; `autorun.bas` no longer links Y2 or sets `WDOG=1`.
- A lost ZMC link, a dropped Y2 link or an axis alarm bit (`AXISSTATUS` 4/8/16/128/256/512)
  puts the machine in a safe state (`RAPIDSTOP(2)`, unlink, `WDOG=0`, datum forgotten).
  Nothing re-enables itself.
- Every command that moves or energises something needs **Arm**; closing vacuum and the
  stop never do. Blow-valve on/off is refused (polarity unproven) — purge only.
- "Set datum" is labelled as what it is, works only disarmed, and is never restored from disk.
- Stop: `RAPIDSTOP(2)` on the ZMC, `101n` / `102n` to the gantry board, vacuum left as is.
- `/api/` refuses cross-origin requests.
- Invented calibration moved to `nozzle-calibration.FABRICATED-backup.json`; the nozzle is
  lowered at the camera only after the gantry has arrived and only for an operator-set nozzle.

### ⚠⚠ What is still open — not closed by any of the above
- ⚠⚠ **No stop reaches the head board.** No head stop command is known; a moving Z or R is
  stopped only by the E-stop.
- ⚠⚠ **Racking is still undetected.** The ZMC `CONNECT` is a controller-side follow, not a
  hardware lock, and nothing compares Y1 with Y2.
- ⚠⚠ **No homing and no travel limits.** Soft limits are relative to a manual datum; the
  ZMC's limit inputs are not read; `PA20` on a `PS100` ships with drive limits off.
- ⚠ `500 pulses/mm` in `machine-state.json` is not verified with a ruler.
- ⚠ This UI bypasses `smt-contract` (arm gate, `degraded.rs`, fault engine) entirely.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-16 (later) — Y2 follow ratio accepted as -1 on the owner's word

The owner chose **ratio -1** (Y2 turns opposite to Y1) on the evidence that the gantry ran
straight with it under the earlier UI. `gantry.y2_direction_verified = true` was set on that
basis. ⚠ This is **not** the §3f hand-turn test with couplings open, and racking is still
detected by nothing. The same day showed this machine's Z sign is the opposite of what the
software assumed, so a sign taken on trust is not a measured one.

## 2026-10-16 (later) — the Delta `ASD-A2-0421-L` drives are fitted

Owner, 2026-10-16: the gantry runs **Delta `ASD-A2-0421-L`** drives — the `-L` exchange that
2026-09-26 recorded as "decided, not fitted" has happened. They are commanded by the `ZMC`
(`192.168.0.11`) in pulse + direction. The `PS100` notes in `CLAUDE.md` describe a drive that is
no longer on the machine.

### What this changes
- ✓ The `-L` has line-driver encoder outputs (`OA 21`/`/OA 22`, `OB 25`/`/OB 23`, `OZ 50`/`/OZ 24`,
  `HARDWARE-FINDINGS.md` §10). Wired to the controller, they give **real position feedback**
  and make racking **detectable** (Y1 vs Y2) — §9.1's plan becomes buildable. ⚠ Not wired, not
  read, no threshold: racking is still **undetected today**.
- ⚠ The motors recorded here are `ECMA-C20604RS`: encoder code `2`, **17-bit incremental**
  (§10, catalogue naming). An incremental encoder **does not keep position through power-off**,
  so the machine still has to home at every power-up; only an absolute (`A`-code) motor with a
  battery box would not.
- ⚠ Observed the same day on this machine: X and Z directions were the opposite of what the
  software assumed, the `ZMC` rebooted several times (once right after a 50 mm move — supply
  dip suspected), and `MAIN.BAS` (not this machine's program) autoruns at every boot.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person. The Delta `-L` has `STO`
hardware, but nothing wires it, so it adds no safety function here.

## 2026-10-17 — a homing cycle and a camera datum recovery, both for a position the machine does not hold

Owner's report: **"when the machine is turned on, the controller cannot find the gantry
position."** That is not a fault — it is the as-built machine, and the reason is recorded
across `HARDWARE-FINDINGS.md` §10.3, §12.3 and §16.3 without ever having been written down
in one place. This entry precedes the code and `HARDWARE-FINDINGS.md` §17, per the standing
rule in `CLAUDE.md`.

### Why the position is unknown at power-on

1. The drives take a pulse train (PT mode) and the motors are **17-bit incremental**
   (`ECMA-C20604RS`). Nothing in the chain holds an absolute position through a power cycle.
2. The only position anyone has is the `ZMC`'s own `DPOS` pulse count, and it is **0 at every
   power-on**, wherever the gantry is standing.
3. ⚠⚠ The machine's X / Y home and limit switches **exist**, and they are wired to the **vendor
   gantry board**, not to the `ZMC` (§12.3 item 3). The vendor's `XY轴回零` button sent `101g`
   to that board and *the board* homed the gantry. Motion moved to the `ZMC`; the switches did
   not follow. **The `ZMC` has no home signal at all.**
4. `autorun.bas` contains no homing of any kind — no `DATUM`, no `DATUM_IN`.

So the owner's report and the 2026-09-12 report that "the gantry used to stop at the
beginning and now does not" are the same fact seen twice.

### What this change adds, and what it does not

- `/api/datum/home` — a real homing cycle: `DATUM()` per axis against a home switch, bounded
  in travel and in time. ⚠⚠ It **refuses today**, naming the missing switches, because
  `homing.method` is `"none"` and no `ZMC` input is mapped. It is the shape of the fix, ready
  for the rewire; it is not a fix that has run.
- `/api/datum/recover-from-mark` — the datum recovered from the fixed reference mark by the
  top camera **with no motion at all**, for the case where the machine was parked over the
  mark and nothing moved it by hand. ⚠ It carries the hand-pushed corner reference forward
  across a power cycle. It is **not** a homing cycle and not independent of that first
  manual reference.
- Neither path says anything about **Y1 against Y2**. The homing cycle moves both Y sides
  together on one switch: it homes the gantry, it does **not** square it, and nothing
  compares the two sides.

### Residuals this does not retire, and one it sharpens

- ⚠⚠ **A homing search on this machine is an unbounded move with a hand on the E-stop.**
  Nothing in the controller enforces a travel limit, the drives' own limits are off, and
  the E-stop is single channel and **needs a person**. The travel bound and the timeout in
  `Invoke-AxisDatum` are **software**, in the same host that would be at fault. The first
  home with couplings closed is done with a hand on the button.
- ⚠ The `DATUM()` mode numbers and the completion check (`DPOS = 0` after a found switch)
  are **not verified on this unit**; the RTSys help is the source for the mode table and no
  value is asserted here as measured.
- ⚠ `500 pulses/mm` is still not verified with a ruler, so every millimetre figure a homed
  position produces is in an unverified unit.
- ⚠ Racking stays **undetected** on every path described here.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

---

## 2026-10-17 (second entry) — the feeder stroke stops blocking the server, and a stop now cancels it

**Not a hardware change.** A change to a safety-relevant code path, logged here first per the
standing rule in `CLAUDE.md`, because it alters *when a stop is served* and introduces a
command that can be in flight while the machine is being stopped.

### What was wrong

`webui-server.ps1` served `/api/feeder/advance` by sending `01<n>k`, sleeping the feeder
row's `间隔时间`, sending `01<n>q`, sleeping again, and sending `01<n>k`. Those two
`Start-Sleep` calls ran on the **one thread that also owns `$listener.GetContext()`**.

⚠⚠ So **`/api/stop` could not be served while a feeder was advancing.** A stop pressed
mid-stroke waited out both sleeps before a single stop frame left the host. With the
default 80 ms interval that is 160 ms of a dead stop button; with a feeder row's own
interval it is whatever that row holds. Nobody had noticed because nothing in this
software runs a placement cycle yet — but the manual feeder buttons are live today.

### What changed

The three frames are timestamped and handed to a worker runspace; the handler returns at
once. The practical gain the owner asked for is that the gantry may travel across the
stroke instead of waiting for it — the boards are `UDP` and **acknowledge nothing**, so
nothing about the link ever required the host to stand still. The safety gain is that the
stop button is answerable at every instant.

`smt_planner::overlap` is the scheduling model behind it: it decides when a stroke must
*start* so that it has *finished* as the nozzle arrives, under one rule — **a feeder is
never stroked while a nozzle is inside it**. `OverlapPlan::violations` re-checks the
finished schedule against that rule rather than trusting how it was built.

### The residual this change creates, and how it is answered

⚠⚠ **Separating the frames in time means a stop can land between them.** A dropped queue
alone is not enough: the `01<n>q` may already have gone out, leaving a solenoid energised
*after* the machine was told to stop. `Enter-SafeState` therefore calls `Clear-FeederQueue`
**before** it disables the drives, and that function sends the off frame for every feeder
that appears in the queue, whether or not its on frame was sent. This is the one rule the
split owes; it is stated in the code at both ends.

### Residuals this does not retire

- ⚠ **The boards never acknowledge, so nobody can know a stroke completed.** Serial
  execution hid that behind a wait that happened to be long enough. Overlapping removes the
  accidental margin: the nozzle now arrives at the instant the last datagram goes out. The
  tape's settle time after that datagram is **not measured on this machine**;
  `FeederAdvance::settle_s` carries it and defaults to zero, which reproduces the vendor's
  own assumption and is an assumption, not a measurement.
- ⚠ A solenoid now fires while the gantry is moving. No new motion — the moves are the ones
  the program already held — but an operator can no longer tell "advancing a feeder" from
  "travelling" by watching.
- ⚠ The off frame sent on cancellation goes out over the same unacknowledged link as
  everything else. It is the best this software can do and it is not a guarantee.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external
device monitoring, no guard interlock, and an E-stop that needs a person — which remains
the only stop that reaches all three controllers.

---

## 2026-10-17 (third entry) — the hand-pushed corner reference retires itself, and Reset becomes the one press

**Not a hardware change.** A change to a safety-relevant code path, logged here first per the
standing rule in `CLAUDE.md`, because it changes **when motion is refused** and makes a
single button command an unbounded move.

### What the owner asked, and why it is right

*"Before, when we did not know the sensors existed, we added manual settings — select and
confirm that the gantry is exactly at the rear-right. Now that the sensors are confirmed and
work automatically, make this part automatic: every time the machine is switched off and on,
press reset once first, then the work starts."* (owner, 2026-10-17)

The hand-pushed corner reference was always a workaround. It is repeatable only as far as the
mechanical end stops are, the X stroke it assumes is **unmeasured**, and it needs a person to
have pushed the gantry correctly and then told the truth about it.

### What changed

- A datum now records **how it was obtained**: `switch_home`, `mark`, or `corner_manual`.
  Nothing downstream had any way to tell them apart before, so the worst reference and the
  best one were the same fact to every gate in the server.
- ⚠⚠ **`Test-GantryReady` now refuses to move from a `corner_manual` datum once a real
  homing cycle is available**, and names the one press that fixes it. Refusing rather than
  quietly running from the worse reference is the point: a silent fallback is how an operator
  comes to believe the machine homed itself when it did not.
- `/api/datum/reset` is the single press after a power-on. It homes on the switches **or
  refuses** — it never falls back.
- A banner above every tab states what the machine currently knows about its own position,
  and stays up until a datum exists. A notice inside one tab is a notice the operator can be
  looking away from.

### ⚠⚠ Why a sensor must prove itself before homing turns on

Homing is not switched on by a setting anybody can type. `/api/io/datum-check` takes a
baseline of every input, the operator triggers that one sensor on the machine, and the server
samples again. Confirmation is granted **only if exactly one input changed and it is the one
named for that axis**; two inputs changing is refused as proving nothing, and the wrong input
changing reports which input the sensor is actually on.

The reason is the hazard, not tidiness: **a homing search on this machine is an unbounded
move.** No controller and no drive enforces a travel limit (`P2-15 = P2-16 = P2-17 = 0`, and
the `ZMC`'s inputs define none), so the only bound is the software travel-and-time limit in
`Invoke-AxisDatum`, in the same host that would be at fault. If the configured input is the
wrong one, the search never sees its switch and runs to the end stop. A number somebody typed
into a file is not evidence for that; a number the controller was **seen** to change is.

When both axes confirm, the server sets `homing.method = "switch"` itself and the corner
reference demotes. That config write is triggered by the operator's own two-step check on the
machine, and it switches on a **refusal**, not a motion.

### ⚠ What is deliberately NOT automatic

**The homing cycle does not start by itself at boot.** It would be easy to add and it must not
be: an unbounded move with nobody standing at the machine is the one thing this project must
not ship. The software's job here is to make the press *required and sufficient*, not to
replace the person. The first homing cycle after this lands is run with a hand on the E-stop.

### Residuals this does not retire

- ⚠⚠ Homing moves Y1 and Y2 together on **one** switch. It homes the gantry; it does **not**
  square it, and **racking stays undetected** — there is no sensor on the left Y side and
  nothing compares the two.
- ⚠ There is no second sensor at either opposite end, so neither axis has a travel limit the
  hardware enforces, homed or not.
- ⚠ `500 pulses/mm` is still unverified with a ruler, so a homed position is a number in an
  unverified unit, and `x_at_home_mm` / `y_at_home_mm` are still `0.0` placeholders until the
  owner's measurement from the mechanical end to where each sensor fires arrives.
- ⚠ The `DATUM()` mode numbers are still unverified on this unit.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-18 — the home sensors are on the ZMC, and Reset becomes a complete homing cycle

**A hardware change, and a change to a motion path.** The owner wired both home sensors to the
`ZMC` on 2026-10-18 — X (upper `EE-SX672`) on `IN0`, Y (lower) on `IN1`, the two reed travel
limits on `IN2` / `IN3` (`docs/HARDWARE-FINDINGS.md` §17.8f) — and reports the wiring exact
and the sensors tested. Logged here first, per `CLAUDE.md`, because it is what lets the
server's header note *"Homing is NOT implemented"* be rewritten, and because Reset now drives
both axes and the head without a further confirmation.

### What the owner asked

*"It doesn't matter where the gantry is: when we press home, it first goes and finds the rear
sensors, goes slower, then comes forward and stops on home."* (owner, 2026-10-18)

### What changed, in the order Reset now runs

1. **Every nozzle up first** (`102w`, as the vendor's own reset did). The search sweeps the
   gantry across the work area; a nozzle left down would hit what is there.
2. **X, then Y, each to its sensor fast, then creeping off it** (`DATUM()`), Y with Y2
   following Y1.
3. The corner is named in the frame this server has always used (rear-right = X at full
   stroke, Y 0), and the gantry **moves out to the factory stop position** (X 113.33 mm left,
   Y 135 mm forward, from `贴片机运行参数.txt`) and stops.

### ⚠⚠ Four defects found in the homing path before it ever ran

None of these had reached the machine — Reset was locked until the sensor check — and each
would have on the first press:

- **Both searches would have run the wrong way.** The modes were a typed `3`, commented as
  the negative search. ZMotion's own example describes `datum(3)` as searching **forward**.
  Both homes are in the negative controller direction (X because `x_sign = -1`, Y because the
  rear is `Y−`), so both axes would have driven **away** from their sensors into the far end
  stops, under a travel bound longer than either stroke. The mode is now **derived** from
  which end the sensor is at; mode 4 for the reverse search is an inference from the same
  pattern, which is why a **wrong-way guard** now stops any search that moves more than
  3 mm the other way.
- **The search would have looked for the wrong level.** The `ZMC` takes an origin input as
  active when **OFF**; an `EE-SX672` in dark-ON mode pulls its input **ON** when the flag is
  in the slot. `DATUM()` would have read "at home" everywhere except at home. The sensor check
  now records the level each input reads while blocked, and the search inverts the input for
  its own duration only.
- **X would have been homed into the wrong frame.** `x_at_home_mm = 0.0` put X = 0 at the
  right-hand end; the soft-limit rule lets a jog run "inward" toward 20 mm, which from there is
  `X+` — physically **into** the right-hand end stop. Replaced by a gap from the end stop in
  the corner frame.
- **Defaults could not be changed.** The server saves the whole homing block on every sync
  and loaded every field back, so the old `IN10` / `IN11`, mode 3 and speeds already in
  `machine-state.json` would have silently replaced the new code. Input numbers and polarity
  now load only once the sensor check has confirmed them; modes and speeds do not load.

### What else changed

- ⚠⚠ **STOP now works during homing.** This server answers one request at a time and a
  search holds it for up to a minute per axis; the page's STOP did nothing meanwhile. During a
  homing cycle the next request is now taken asynchronously: STOP or disarm is carried out at
  once, a status poll is answered, anything else is refused as busy.
- ⚠⚠ **Whether Y2 follows a redefinition of Y1 is measured, not assumed.** `DATUM()` zeroes Y1
  when it finds the switch. If this controller's `CONNECT` took that as motion, Y2 would be
  driven by the whole search distance with Y1 standing still. At every arm, before the drives
  come on (`WDOG=0`), Y1's counters are moved 100 pulses (0.2 mm) and back while Y2's commanded
  position is watched. If Y2 followed, Y homing is **refused**. The probe's own worst case is
  Y2 moving 0.2 mm and back, and only if `WDOG=0` does not hold the pulses. Counters are also
  no longer written with the link in place.
- A search that **starts on its sensor** first moves off it — inward, at most 30 mm, until
  the input clears — rather than trusting `DATUM()` with that case, which is not documented in
  this repo; the wrong guess pushes the axis into its own end stop.
- The sensor check is **one press**: the page polls the inputs while the operator holds a
  finger in each slot in turn. It is the same proof — exactly one input changed, and it was the
  named one — plus the polarity.

### Residuals this does not retire

- ⚠⚠ **Racking stays undetected.** Y1 and Y2 home on one switch; nothing compares them.
- ⚠⚠ **No travel limit is enforced by any controller or drive.** The reed switches on `IN2` /
  `IN3` are wired and **read by nothing**; `NoControllerSideTravelLimit` stands.
- ⚠ Each home sensor sits at the mechanical extreme (owner), so the room to stop past it is
  unmeasured and may be none. The search runs at 20 mm/s with explicit deceleration for that
  reason; `SPEED` / `CREEP` are not validated on this unit.
- ⚠ The Y-link probe tests a counter write, not `DATUM()` itself. It is the closest thing
  measurable with the drives off; the first Y home is still watched with a hand on the E-stop.
- ⚠ The head board acknowledges nothing: "nozzles up" is the vendor's `102w` and a fixed
  3 s wait, not a confirmation.
- ⚠ `500 pulses/mm` is unverified with a ruler, so the stop position and every homed
  coordinate are in an unverified unit; the X/Y pairing of the factory stop figures is open
  (`docs/HARDWARE-FINDINGS.md` §17.8e).
- ⚠ Park and the absolute move still hold the server while they run, and STOP is not served
  during them.
- The homing cycle still does **not** start by itself at boot (2026-10-17, third entry).

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-18 (second entry) — the home search moves from `DATUM()` to a search this host drives and watches; Reset arms first

**A change to a motion path, logged first per `CLAUDE.md`.** Owner, after confirming both
sensors with the new check: *"the sensors are confirmed but it won't arm … one button: it
arms, I press reset, it goes to the right corner, the sensor confirms the position, it goes
onto home and stops."*

### Why `DATUM()` is replaced

The first entry today made `DATUM()` usable by stacking three things on top of it, each
answering a controller behaviour this repo **cannot confirm**: which way mode 4 searches (a
wrong-way guard), which input level `DATUM()` takes as "home" (`INVERT_IN` from the recorded
polarity), and whether Y2 follows `DATUM()`'s own zeroing of Y1 (a probe at every arm that
writes Y1's counters with the link in place, and refuses Y homing unless it measured "no").
The probe is in the arm path, and arming is what stopped working on the machine. Whatever the
exact cause, a search that needs three inferred behaviours and a probe in the arm path is the
wrong design.

The search is now **driven and watched by this host**, with plain moves:

1. `MOVE` toward the sensor at 20 mm/s, the input read in a tight loop; the moment it reads
   blocked, `CANCEL` (decelerating). Overshoot ≈ one poll × 20 mm/s + deceleration ≈ 0.2 mm.
2. `MOVE` back out at 2 mm/s, the input read the same way; the position where it reads clear
   is home, known to about one poll × 2 mm/s ≈ 0.01 mm.

It depends on **none** of the three: the direction comes from `x_sign` (confirmed on the
machine 2026-10-16) and the end each sensor is at; the level from the sensor check; and no
linked axis is ever redefined — the counters are written only with the Y2 link out, once at
the end (`Set-Datum`). The search writes no counter at all.

⚠⚠ **The arm probe is removed, by the owner's decision (2026-10-18, 04:23 UTC).** On the new
path it had no consumer, and it was the only place left in the server that wrote Y1's counters
with Y2 linked. Because removing it removes a safety check, it was put to the owner as a
question first rather than done; he chose to remove it. Removed with it: the homing blocker
and the Reset refusal that rested on its result.

What still holds the hazard it measured: the only remaining write to the gantry counters is
`Set-GantryCounters`, which cancels the Y2 link before writing and relinks after, and the
offline simulator counts every write to Y1's counters while Y2 is linked and fails the run if
any homing path makes one. ⚠ Whether this controller's `CONNECT` moves Y2 on a redefinition
of Y1 is now **not measured anywhere** — so any future code that writes `DPOS`/`MPOS` on axis 1
must go through `Set-GantryCounters`, never directly.

### What else changed

- **Reset arms the gantry itself** if it is not armed, with the same arm sequence as the ARM
  button, then homes. The page asks once before it energises the drives.

### Residuals

- ⚠ The edge is found by host polling, so its precision depends on the LAN round trip to the
  `ZMC`; a stalled link stalls the stop. The search still has its travel and time bounds, STOP
  is served during it, and the hand on the E-stop is still required.
- ⚠ A wrong `x_sign` or a wrong `x_home_dir` / `y_home_dir` would send an axis away from its
  sensor until the travel bound — the same exposure every jog already has to `x_sign`.
- Everything listed under today's first entry still stands: racking undetected, no
  controller- or drive-enforced travel limit (the reeds are read by nothing), the home sensor
  at the mechanical extreme, `102w` unacknowledged, `500 pulses/mm` unverified.

`SafetyResidual::AS_BUILT` is **unchanged**.

### Later the same morning — a disarm now says why

The owner, after the probe came out: *"it still won't arm."* The page had **never shown** why
the machine disarmed itself: an axis alarm in `Sync-Hardware-State` calls `Enter-SafeState`,
whose reason went into a field (`last`) the page does not display, so the ARM button simply
stayed off. Now a failed arm comes back as a refusal the page shows, an automatic disarm is
shown when the next status poll sees it, and an axis alarm names its `AXISSTATUS` bits in words
(`Get-AxisStatusText`, Persian on the page).

⚠ The alarm mask's comment was **one bit off** from ZMotion's `AXISSTATUS` table (four of its
bits confirmed against ZMotion's own worked examples). By the table the mask is remote-axis
link error (4), remote drive error (8), **forward** hardware limit (16), HOLD input (128),
following error limit (256) and **forward** soft limit (512). Its value is unchanged. ⚠ It
does **not** include the reverse hardware limit (32) or the reverse soft limit (1024) — a gap,
recorded here and not closed blind while the machine cannot arm; no input is configured as a
hardware limit today (`FWD_IN`/`REV_IN` are not set by this server or `autorun.bas`).
## 2026-10-18 (later) — MAIN.BAS limit inputs blocked X, and the alarm mask was one bit off

The first Reset on the machine armed and immediately stopped: `SAFE STATE: Axis 0 alarm
(AXISSTATUS=48)`. Read off the controller: `FWD_IN(0) = REV_IN(0) = 0` and `FWD_IN(1) = 2`,
left by `MAIN.BAS` (another machine's program, autorun at every ZMC boot). `IN0` is now the
X home sensor and `IN2` the X reed limit, so X showed both hard limits at once (16 + 32) and
could not move at all, and Y1 had the X reed as its forward limit.

### What changed
- Arming clears `FWD_IN`, `REV_IN` and `DATUM_IN` on axes 0, 1 and 2. No input is a
  controller-side limit or origin on this machine; the home search reads its sensors itself.
- `$axisAlarmMask` is corrected against the RTSys help table: 4 comms, 8 remote drive error,
  16 / 32 forward / reverse hard limit, 256 following error, 512 / 1024 soft limits. It had
  treated 128 (the HOLD input) as an alarm and missed 32 and 1024.

### ⚠ Residuals unchanged
- ⚠⚠ With the limit inputs cleared, **no input stops an axis in the controller**. The reed
  limits on `IN2` / `IN3` are read by nothing until they are configured as limits on purpose
  (`NoControllerSideTravelLimit` stands for both axes).
- `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
  monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-18 (fourth) — the home search runs 2.5× faster; the stop past the sensor is measured, not assumed

The first Reset on the machine homed both axes and stopped on the factory stop position
(owner, 05:03 UTC: *"it came exactly here and stopped"*), and the owner asked for it faster:
*"the reset is very slow, can you make it faster, the sensors work accurately"*.

The sensors' accuracy is not what limits the search speed. The home is the point where the
input clears on the **creep** out (2 mm/s, unchanged), so precision does not depend on the
fast approach at all. What the fast approach decides is how far the axis **slides past the
point where its sensor fires** before it stops — and each sensor sits at its axis's mechanical
extreme with an unmeasured margin (§17 of `docs/HARDWARE-FINDINGS.md`). So the change keeps
that slide about where it was rather than letting it grow with speed:

- `search_speed` 20 → **50 mm/s** (10000 → 25000 pulses/s at 500 pulses/mm).
- During the search only, `SRAMP` = 0 and `DECEL` = 2,500,000 pulses/s² (5000 mm/s²), both put
  back afterwards with `SPEED` / `ACCEL` / `DECEL`. The arm sequence sets `SRAMP = 50`; an
  S-curve stretches every stop by about `v × SRAMP / 2` (0.5 mm from 20 mm/s if `CANCEL` honours
  it — not confirmed for this controller), so dropping it for the search is most of the margin.
- The fast approach now cancels **before** it reads the position (it used to read, then cancel:
  one extra LAN round trip of travel), and checks `IDLE` every fourth poll instead of every poll.
- Estimated slide past the firing point: ≈ 0.3 mm of link latency + ≈ 0.25 mm of deceleration
  ≈ **0.5 mm**, against ≈ 0.3–0.8 mm for the 20 mm/s search that already ran on this machine.
  ⚠ An estimate. **Measured now on every Reset**: the stop position minus the edge, per axis,
  is reported in the result line ("past the sensor: X … mm, Y … mm"), so the first fast Reset
  says what it actually did.
- The move out to the stop position uses the jog speeds (X 500, Y 200 mm/s) instead of 200 /
  120 mm/s. It is an ordinary move with a known endpoint inside the stroke.

### ⚠ Residuals unchanged
- ⚠⚠ The margin past each sensor is still **unmeasured**. If it is smaller than the slide, the
  axis touches its end stop at a few mm/s. Run the first fast Reset with a hand on the E-stop,
  and read the "past the sensor" figures it reports.
- ⚠⚠ Nothing in the controller stops an axis on any input (see the previous entry): the search
  is bounded by this host's polling, travel bound and timeouts, and a stalled link stalls it.
- ⚠ Correction to the previous entry: `$axisAlarmMask` still **includes** 128 (HOLD). The line
  "it had treated 128 as an alarm" describes the old value; the corrected value keeps it.
- `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
  monitoring, no guard interlock, and an E-stop that needs a person. Racking is not detected.

## 2026-10-18 (fifth) — X and Y search together; the search speed stays at 50 mm/s

Owner, 05:52 UTC: *"the reset is still very slow, double it."* The first Reset at 50 mm/s had
just measured how far each axis ran past its sensor before stopping: **X 1.51 mm, Y 1.54 mm**
— three times the 0.5 mm estimated in the fourth entry. Doubling the search speed would put
that near **3 mm** (latency and any S-curve both scale with speed) into a margin nobody has
measured, at the end of travel where the owner says the sensor sits. And it would barely
shorten the Reset: the 2 mm/s creep that finds the edge has to come back over the longer
slide. So the speed is **not** raised, and the time is taken out elsewhere:

- **X and Y run their fast approaches at the same time** (`Invoke-GantryHome`). The two
  sensors are independent — X's is fixed on the beam and sees the head, Y's is fixed at the rear
  and sees the gantry (`docs/HARDWARE-FINDINGS.md` §17.8c) — so neither search needs the other
  axis anywhere. The creeps still run one axis at a time, so each edge is watched on its own
  and is as precise as before.
- BASE is pointed at the axis still searching *between* looks, not after a hit, so the axis
  that meets its sensor first from the stop position (X) is cancelled one round trip sooner
  than before; Y, when it meets its sensor second, likewise.
- The move out to the stop position runs X and Y together (both ends inside the soft limits,
  so the line between them is too), and the idle polls during homing wait 10 ms, not 50.
- Each Reset now also reports how long it took and **how many ms each sensor read took**
  during the search. That separates the two candidate causes of the 1.5 mm: link latency
  (≈ 10 ms per read would explain it) or an S-curve still applied to the stop (`SRAMP`; a
  fast read would point there).
- In the offline simulator, from the stop position: 9.5 s → 6.9 s. On the machine expect
  roughly 13 s → 9–10 s; the fixed 3 s nozzle-up wait and the two creeps are what is left.

Also in this change: a lift, rotation or Z home sent to a head board that does not answer ping
is **refused**, where before it was sent into nothing and recorded as made. Reset still sends
its nozzle-up command when the head board does not answer, but no longer records the nozzles
as raised, and says to look.

### ⚠ Residuals
- ⚠⚠ **New with this change: a link lost mid-search now leaves TWO axes running toward their
  end stops instead of one.** Nothing in the controller stops an axis on any input; the
  search is bounded by this host's polling, so a stalled link stalls both stops. The offline
  simulator shows exactly this (Y reaches its end stop in the "controller stops answering"
  case). Hand on the E-stop during a Reset.
- ⚠⚠ The margin past each sensor is still **unmeasured**; the measured slide is 1.5 mm.
- `SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
  monitoring, no guard interlock, and an E-stop that needs a person. Racking is not detected.

## 2026-10-18 (later) — 102w hangs the head board; Reset and Z home no longer send it

Watched on the machine (head-board ping every 0.2 s against every server message): the head
board answered continuously through vacuum and Z commands, then stopped answering the network
at 01:09:53, the moment Z home (`102w`) was pressed, and stayed silent with its cable link up
until its power was cycled at 01:12 (it answered 5 s later). The earlier report "after two
commands it disconnects" is the same thing: Reset's first step was `102w`.

The likeliest reason, not proven: `102w` homes **twelve** Z axes and only **eight** are fitted
(`docs/head-geometry.md`), so the board waits for sensors 9-12 and stops servicing its network.

### What changed
- `/api/head/z-home` refuses and says why; the button is labelled disabled.
- Reset no longer raises the nozzles. ⚠⚠ Nothing raises them before the gantry sweep now: the
  operator must see every nozzle up before pressing Reset, and the result says so.
- The simulator asserts Reset never sends `102w`.

### ⚠ Open
- Z has no homing at all on this machine now; "nozzles are at the top (Z zero)" is the
  operator's word. A per-nozzle home, or `102w` with nozzles 9-12 masked, is not known.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-18 (later) — the head board needs its parameters and 101w after power-on

Measured on the machine, raw UDP with the board's reports captured on UDP 6666:
- The head board reports to **192.168.2.106** (the factory PC; it ARPs for it). With that
  address added to Ethernet 2 (and 192.168.1.106 to Ethernet, for the gantry board) its reports
  arrive: `z,<pulses>,s`, `D`, `z1`..`z8`, `P`.
- Without anything else, after power-on the board does **one** move and then ignores motion.
- The eight `:2000` frames of the vendor's 保存设置 from this machine's run-parameter file
  (`50100.00p 61100p 6210p 71300p 72100p 81100p 8210p 91300p`, not the moving 51/52/53p),
  then the vendor reset's `001q`..`008q` and **`101w`**: every nozzle homed on its sensor
  (`z1 z3 z4 z5 z6 z7 z8`, then `P`), and nozzle 4 went down/up three times and rotated three
  times. Z scale confirmed: 1000 steps = 10 mm.

### What changed
- Reset and the Z home button run this head reset (`Invoke-HeadInit`) and wait for `zN` / `P`.
  A nozzle that does not report home is named and may only move up.
- `z_max_down_mm` 15 -> 42 (owner: the feeder pick is 39 mm down).
  ⚠ Until the next commit it was **not in effect**: `machine-state.json` (rewritten with the
  head settings on every sync) still held 15 and was read back over the code at start. The saved
  value is no longer read back, so 42 mm is the limit after the next server start.

### ⚠ Open
- ⚠ **Nozzle 2 did not report home** (`z2` missing): its sensor, cable or mechanics need a look.
- The parameter frames are written to the head board's non-volatile memory at every reset.
- `102w` is still never sent.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-18 (later) — gantry speed becomes a chosen level; a nozzle left down stops long gantry moves

The owner (12:24): *"raise the pick speed and the machine's acceleration, I want maximum
performance"*, and *"about 33 mm down the nozzle reaches the feeder"*.

### What changed
- Every gantry move (jog, absolute move, park, the end of Reset, the bottom camera) now takes its
  speed, acceleration, deceleration and S-curve from one profile (`$motionCfg`,
  `Set-GantryProfile`), instead of figures copied into each handler.
- **Level 1 is the default and is exactly what every move sent before** (X 500 mm/s and
  3000 mm/s², Y 200 mm/s and 1000 mm/s², FASTDEC X 6000 / Y 4000 mm/s², SRAMP 50 ms; the
  homing simulator checks the controller commands byte for byte). Park and the bottom camera
  keep their own lower caps. Levels 2-5 go up to X 1000 mm/s and 16000 mm/s², Y 1000 mm/s and
  9000 mm/s²; a faster level reaches the controller only when the owner picks it on the page,
  and only with the next move. Speed is capped at the ZMC's 500 kpps, and at its own
  `MAX_SPEED` when arming reads a lower one.
- The page measures what a level costs: centre on the top-camera marker, five round trips to
  the far corner of the safe area, the marker's return error each time, and the camera's own
  noise beside it. That is the **return** error, not absolute accuracy.
- The head board's Z high speed (`71p`) and Z acceleration (`81p`) can be multiplied ×1.25,
  ×1.5 or ×2, sent at the next head reset. Default ×1 (the vendor's 300 / 100, unit unknown).
- **New check:** a gantry move longer than 2 mm is refused while any nozzle was last sent more
  than 10 mm down, and Reset stops before the gantry moves if such a nozzle was not seen home in
  the head reset. Before this, nothing stopped the gantry with a nozzle in a feeder. 10 mm is
  inferred, not measured (the pick plane is ~33 mm down; bottom-camera focus is ~6 mm).
- The default pick depth is the owner's 33 mm until one is taught.

### ⚠ Residuals, and what a faster level adds to them
- ⚠ **Nothing on the machine supervises speed.** No controller or drive enforces a travel
  limit. The Delta drives' alarm outputs reach nothing (HARDWARE-FINDINGS §16.2, DB15 pin 7 not
  wired), so a drive that trips on a hard acceleration goes servo-off while the ZMC keeps
  counting; if that is one Y side, the gantry racks and **nothing detects it**.
- ⚠ The nozzle check knows only what this server **commanded**. The head board reports no
  height, and Z is an open-loop stepper: a stalled nozzle that did not come up is recorded as up.
  A faster Z makes that stall more likely, which is why its factor stays ×1 until raised by hand.
- ⚠ From a higher speed the gantry runs further before it stops, and the E-stop is
  single-channel and needs a person.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-18 (later) — a software stop could rack the gantry after a speed-level change; Y1 and Y2 now carry identical braking

Found by the 2026-10-18 gap audit, in code this project added the same day (the speed levels
above).

### What was wrong
- Y2 follows Y1 through `CONNECT`. Every software stop (STOP, disarm, an axis alarm, a home search
  that times out or loses the controller) is `RAPIDSTOP(2)`, and the server's own comment records
  that `RAPIDSTOP` ends the `CONNECT`. From then on each Y side brakes on **its own**
  `FASTDEC`/`DECEL`/`SRAMP`.
- Arming wrote those to both Y axes. After that, `Set-GantryProfile 1` (every Y move) and the home
  search wrote **Y1 only**. Before the speed levels that did not matter, because every move sent
  the same figures arming had written. Since the levels it did: arm at level 1, pick level 5, and
  a stop from 1000 mm/s brakes Y1 at 13,500 mm/s² and Y2 at 4,000 mm/s², which is 37 mm against
  125 mm of stopping distance, **about 88 mm of commanded racking** (level 3: about 21 mm). During
  the home search Y1 also ran with `SRAMP=0` and `DECEL` 5000 mm/s² while Y2 kept the arm-time
  values.
- Nothing reads `DPOS(2)` after a stop, and the next datum writes `DPOS(2) = -DPOS(1)`, so the
  counters would have agreed while the beam stayed twisted.

### What changed
- Every write of `SPEED`, `ACCEL`, `DECEL`, `FASTDEC` or `SRAMP` to Y1 now goes to Y2 first, with
  the same value (`Set-AxisParams`), in the profile and in the home search, and the search saves
  and restores Y2's figures alongside Y1's. Y1 and Y2 therefore brake alike from any stop.
- The homing simulator now models these parameters per axis and fails any `RAPIDSTOP` that finds
  the two linked Y axes with different braking parameters. It fails on the old code for a level
  change followed by a stop, and for a STOP pressed during the home search.

### ⚠ Residuals
- ⚠ **How `CONNECT` behaves under `RAPIDSTOP` on this ZMC has not been measured.** If each side
  brakes on its own parameters, identical parameters make them brake alike. If the slave instead
  stops dead, the racking is set by the master's stopping distance and this change does not cover
  it. Settling it needs one low-speed stop at the machine (50 mm/s or less) reading `DPOS(1)` and
  `DPOS(2)`, with the owner's hand on the E-stop. Holding the link through the stop (stopping Y
  with `CANCEL` on the master, or an `AXIS_MODE` that keeps the link) is the fuller fix and is
  not written until that test says which is needed.
- ⚠ Nothing compares `DPOS(2)` with `DPOS(1)` after a stop, and **racking is still undetected**:
  the drives' encoder outputs reach nothing, and a Y drive that trips servo-off is invisible.
- ⚠ Until this change is on the machine, a stop at any speed level other than the one the machine
  was armed at decelerates the two Y sides differently.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

## 2026-10-19 — a stop could still leave a feeder solenoid on; the feeders now stay halted until the next arm

**Not a hardware change.** A change to a safety-relevant code path (production-cycle plan step
3), logged here because it corrects what the 2026-10-17 (second entry) promised and changes
what a stop leaves behind.

### What was wrong
- The 2026-10-17 entry made one rule of the feeder worker: a stop sends the off frame `01<n>k`
  for every feeder in the queue, so nothing is left energised. The rule was kept in letter and
  broken by a race. The worker took its due frames under the queue lock and **sent them after
  letting it go**; a stop whose `Clear-FeederQueue` ran in that gap sent its `k` first and the
  worker's `01<n>q` after it. Re-run on loopback, 11 of 200 stops ended with a feeder's last
  frame `q`: a solenoid energised after the machine was told to stop, until something else
  sent that feeder a `k`.

### What changed
- The worker takes **and sends** its due frames while holding the queue lock, so a frame it
  has taken is on the wire before the stop's `k`, never after it. Under the lock it does nothing
  else: its one socket is made outside it and kept (a new one only after a send that failed),
  and its frames are ordered by a plain loop.
- A stop now sets a halt under that lock. While it is set the worker sends nothing and no new
  stroke is queued or started (`/api/feeder/advance` refuses). Only arming releases it: after any
  stop the feeders stay still until the operator arms again.
- A stroke's last `k` never leaves sooner than the interval after its `q` did, even when the
  `q` went late, as the vendor's own `Sleep` between them promised.
- `/api/feeder/advance` refuses a feeder outside 1..80 (until now answered as if done) and an
  interval outside 10..500 ms.
- `scripts/test_feeder_stop.ps1` runs the real worker against 400 stops around the moment a
  `q` falls due: none ends on `q`. On the old code 5 to 30 of 400 did.

### ⚠ Residuals
- ⚠ **A server process killed or frozen between a stroke's `q` and its last `k` still leaves
  that solenoid energised.** Nothing on the gantry board turns it off (production-cycle plan step
  11).
- ⚠ `k` is the rest state only because it is the first and the last frame of the vendor's own
  stroke (`docs/udp-protocol.md` §10.21). If the owner's stroke video shows otherwise, every rest
  frame this software sends is wrong together.
- ⚠ The gantry board acknowledges nothing. "At rest" is when the last `k` **left this PC**, not
  when the board took it and not when the tape settled, which is not measured on this machine.
- ⚠ Ordering is kept on this PC's side only; two frames sent over the one unacknowledged link
  are assumed to arrive in the order sent.
- ⚠ **A stop waits for the worker's queue lock** before its own frames go, and that lock now
  covers the worker's sends too, and any pause (a garbage collection) that lands inside them. Measured on
  loopback in PowerShell 7 at a random instant with 1 to 6 strokes in flight: a median of
  0.01 ms, 99 in 100 under 2.3 ms, the worst 8.7 ms; with garbage collections forced alongside,
  99 in 100 under 8.4 ms and the worst 41 ms. **Not measured in Windows PowerShell 5.1 x86 on the
  machine PC**, where it must be before anything leans on it.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person. No controller or drive
enforces a travel limit, racking is undetected, a Z height is a belief, and no software stop is
proven to reach the head board's Z lifts.

## 2026-10-19 (later) — every stop sends the vendor boards' stop frames first, and a lost ZMC disarms the machine

**Not a hardware change.** A change to a safety-relevant code path (production-cycle plan step
5), logged here because it changes what every stop sends and in what order.

### What was wrong
- Only the STOP button (and a STOP or disarm taken during homing) sent the vendor boards their
  stop frames, and only after the whole ZMC sequence: about 412 ms after the press with a ZMC
  answering in 1 ms, about 7.3 s with one whose every call runs to its 1000 ms timeout. The homing
  watch sent a `RAPIDSTOP(2)` of its own ahead of that.
- A disarm, an axis alarm, Y2 found unlinked, a following error or racking, a move timeout and a
  failed homing step sent the vendor boards no stop frame: no `106r` to the head board, no jog
  stop to the gantry board (only the queued feeders' rest frames).
- When the ZMC was lost (not connected, not answering, or its own program running again), the
  server cleared its own flags and left the machine **armed**: the head, the feeders and the
  conveyor stayed live, and nothing was sent anywhere.

### What changed
- Every stop goes through one function, `Invoke-Stop`, with each stage in its own `try`: the
  feeders halt and every queued feeder gets `01<n>k`, `106r` goes to the head board, the closing
  frame of any blow pair the server left open, then `101n`, `102n` and `106r` to the gantry
  board; **then** the ZMC (`RAPIDSTOP(2)`, 300 ms, `WDOG=0`, the Y2 relink) while it is
  connected; then the machine is disarmed. Simulated: `RAPIDSTOP(2)` gone 1.3 ms after the stop
  began with a 1 ms ZMC; with a 1000 ms one, every board frame by 0.3 ms and the thread released
  after 2.3 s (the relink is left to the next sync when `WDOG=0` took 500 ms or more). A board
  stop frame whose send fails is sent once more, through a new socket.
- A homing search's own failure (a sensor it can no longer read, a fast approach that runs out
  with the other axis still moving, a search, creep or settle that runs out of time) sends the
  board frames and `RAPIDSTOP(2)` when it is found, in the same order, where it used to send
  `RAPIDSTOP(2)` alone and leave the board frames to the safe state that followed: one ZMC call
  later after a timeout, about 16 s later when the ZMC had stopped answering, because the search
  first wrote its saved axis parameters back one 1000 ms timeout at a time. That write-back is
  now given up at its first call taking 500 ms or more; every move sets its own profile, and
  arming sets all three axes'.
- The order is one constant, `$stopOrder = 'boards_first'`, a default taken for the owner that he
  may change (`'zmc_first'` puts `RAPIDSTOP(2)` first, at the cost of holding the board frames for
  one ZMC call).
- `gantry.zmc_lost_stops` (default true, a default the owner may change): the ZMC's connection
  lost, the ZMC not answering, or its program running again, while the machine is armed or the
  gantry enabled, enters the safe state (the restart check while the datum is set, or while armed with this flag
  true, from 2026-10-20). Since 2026-10-20 that includes a machine armed with the
  gantry off whose connection is found lost: arming without a ZMC is allowed, and the next sync
  disarms it (the 2026-10-20 entry below). A ZMC that has stopped answering is still sent
  `RAPIDSTOP(2)` and `WDOG=0` after the board frames, about 2.3 s of the request thread when it is
  really gone. False keeps the behaviour before this change.
- `scripts/test_stop_core.ps1` runs every caller against a simulated clock and checks the order,
  the timing, a ZMC that is not connected, a head send that throws, and a homing search that
  loses its ZMC or runs out of time.

### ⚠ Residuals
- ⚠ **`106r` now goes out on every safe state, and its effect is unproven.** No software stop is
  known to reach a head Z lift: after a stop a lift may finish its commanded move. What a stop is
  known to reach is still the ZMC (while it answers) and the feeder queue.
- ⚠ **A lost ZMC is never reached by its stop**, and one that has stopped answering is sent a
  `RAPIDSTOP(2)` and a `WDOG=0` it may never receive. The boards get their frames and the server
  disarms, but a move the ZMC was running goes on until it ends or until the E-stop.
- ⚠ **A machine armed with the gantry off is not stopped when the ZMC's connection is found
  lost**: the head, the feeders and the conveyor stay armed, as they were armed without it.
  **Qualified 2026-10-20 (the entry at the end of this file):** under the default
  `gantry.zmc_lost_stops` true that no longer holds, because the machine is now stopped and
  disarmed and its vendor boards get their stop frames. With the flag false it still holds as
  written. It stays open until the change is confirmed on the machine (test 5 of
  `device-tests-batches-2-3-fa.md` in the shared project folder, outside this repository).
- ⚠ Nothing any stop sends is acknowledged: a board frame "sent" left this PC, nothing more. The
  stop runs on the request thread, so it waits for the request being served, and a frozen server
  sends nothing.
- ⚠ The board frames now leave before `RAPIDSTOP(2)` instead of after it, so the ZMC's own stop
  waits for them: their own time (about 0.3 ms on a simulated clock with stub sends) **plus any
  wait for the feeder worker's queue lock**, which a stop takes first. That wait is the one
  measured in the 2026-10-19 entry above, with PowerShell 7 in a sandbox, and it is **not
  measured in Windows PowerShell 5.1 x86 on the machine PC**. It is not a ZMC timeout.

`SafetyResidual::AS_BUILT` is **unchanged**: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person. No controller or drive
enforces a travel limit, racking is undetected, a Z height is a belief, and no software stop is
proven to reach the head board's Z lifts.

## 2026-10-19 (step 6) — STOP is served while the gantry parks or goes to the bottom camera

### What was wrong
- `/api/park` waited for each axis with `Wait-AxesIdle` (up to 30 s per axis) and
  `/api/calibration/move-to-bottom-cam` waited up to 20 s, holding the server's one thread. A STOP
  sent during either was not read until the axes arrived or the wait ran out, and the page's status
  polls queued behind it.

### What changed
- Both waits are `Wait-GantryServingStop`, which is `Wait-IdleServingStop` with the busy word set to
  `parking` or `moving to the bottom camera`. A STOP or disarm is served through `Test-StopRequested`
  during the wait, at once, by the stop core as every other STOP is. The request that was waiting
  then ends with the stop's state: `/api/park` does not move the next axis, and the bottom-camera
  move does not lower a nozzle or turn on its light.
- A status poll is answered during the wait. Any other request is refused with
  `Busy: the gantry is parking. Only STOP is served until it finishes.` (or `moving to the bottom
  camera`), and the page translates it.
- A timeout still enters the safe state with cause `move_timeout`, as before. The wait does not send
  the board frames itself on a timeout (`$stopOnTimeout` is false here), so the timeout is one stop
  with one record, as it was.
- The poll interval of these two waits is 10 ms (it was 50 ms in `Wait-AxesIdle`), so the ZMC is
  asked `?IDLE` five times as often during a park or a bottom-camera move. No other ZMC traffic is
  added.
- The absolute move (`/api/moveto`) does not wait, and is not changed.

### What this does not change
- A STOP's answer still follows the stop core's own wait: `Disable-Drives` sleeps 300 ms after
  `RAPIDSTOP(2)` before `WDOG=0`, and the answer is written after the stop. The board frames and
  `RAPIDSTOP(2)` are sent first. ⚠ **Corrected in the 2026-10-19 (review) entry below:** this entry
  said "within a few milliseconds of the stop's start", and that was not measured. What is tested is a
  limit of 200 ms on a simulated clock. `scripts/test_stop_during_waits.ps1` takes the first board frame
  and `RAPIDSTOP(2)` from the press in park X, park Y and the bottom-camera move. Its last run measured
  51.6 to 81.1 ms for the first board frame (116.7 ms with the ZMC silent on `?IDLE`) and 52.0 to 97.8 ms
  for `RAPIDSTOP(2)`. That is a simulator with stub sends under PowerShell 7 in a sandbox, not the machine.
  The STOP answer was 423 ms after the press in park X, so it comes some hundreds of milliseconds after
  the press, not within 200 ms. The timing
  constant is not changed here; this is an owner decision if the answer is to come sooner.
  The 2026-10-19 review adds order checks: in each STOP case the board stop frames go before `RAPIDSTOP(2)`, and
  `RAPIDSTOP(2)` goes before `WDOG=0` (by position in the sent list), with one `Start-Sleep` of 300 ms between the
  two sends, read from the stop core's source. The 200 ms and 1.5 s limits are asserted in the simulator, and the
  device test list that measures them is written (in the shared project folder, outside this repository) but has not been run, so they are not yet measured on the machine. The first-board-frame limit
  went over 200 ms in some runs on this host: at 214.5 ms in one run of the HEAD test on a copy of the 65efa7c server,
  and at 871.8 and 950.2 ms in two more runs there (scratchpad logs `run_waits_head_on_65.txt`, `rep65_3.txt`,
  `headtests_test_stop_during_waits_on_65.txt`); and at 243.8 and 202.9 ms on a copy of the repaired tree in two of
  three back-to-back runs (scratchpad logs `ab-logs/final.1.log`, `ab-logs/final.2.log`). No scratchpad log names a
  cause, so none is stated here. Of the runs above, only the 202.9 ms run has a recorded overlap: another run's output
  (scratchpad `probe_tick.log`) was written inside its window. The logs do not record what else ran during the others,
  so this entry does not call them serial or non-serial. They were not reproduced by the serial run of 2026-10-20
  (scratchpad `serial2026-10-20_waits.log`: 41.8 ms for the same check, and no first board frame above 117 ms), by a run
  made alone for this repair (scratchpad `fix_waits_run.txt`: 42.5 ms for the same check), or by the verifier's three
  reruns (scratchpad `flake_waits_1.txt` to `flake_waits_3.txt`: 42.8 to 43.2 ms for the same check).
- A park or bottom-camera move stopped by a STOP does not raise the nozzles. The stop does not raise
  Z (its design: `docs/SAFETY-RESIDUALS.md`, 2026-10-19 entries of production-cycle step 5).

### ⚠ Residuals
- ⚠ **A STOP taken during a park or a bottom-camera move is recorded with `via` = `homing_watch_stop`**.
  The name belongs to the watch, not the work; the journal's fault-902 rule reads it (`VIA_902`,
  `journal_store.py`), so the record is still an operator STOP. ⚠ **Corrected in the 2026-10-19 (review)
  entry below:** this bullet also put a disarm under 902. A disarm taken in the same wait is recorded with
  `via` = `homing_watch_disarm`, which that rule does not read. It is a `stop.software` without fault 902,
  with cause `software_stop`, as a homing watch's disarm already was (step 5). Whether it should carry 902
  is an owner decision, awaiting confirmation.
- ⚠ **`106r` is still unproven.** The STOP sends `106r` to the head board like every stop, and no
  software stop is known to reach a head Z lift: a nozzle moving down at the moment of the STOP may
  finish its move.
- ⚠ **Nothing a stop sends is acknowledged**: a board frame "sent" left this PC, nothing more.
- ⚠ A single-channel E-stop, which needs a person, remains the only stop known to reach all three
  controllers. There is no external device monitoring (EDM), no guard interlock, no controller- or
  drive-enforced travel limit (the soft limits live only in this host), racking (Y1 against Y2) is
  undetected, and a Z height is a belief.

## 2026-10-19 (step 6, second entry) — the purge is bounded, and a STOP during it closes its blow

### What was wrong
- `/api/head/purge` took its time from the query without a bound (`[int]`, so 5000 held the thread
  for 5 s, and a non-number threw). Its two sleeps could not be interrupted.
- A purge opens a blow valve (`00<n+12>k`) and no stop knew about it, so a STOP during the pulse
  left that blow open. The only closing frame was the purge's own, after its sleep.

### What changed
- The pulse must be a whole number of milliseconds from 20 to 300. Anything else is refused with
  `Purge ms must be a whole number from 20 to 300 - nothing was sent.` before any frame is sent.
  The page sends 120 and 150 ms.
- The two sleeps (the 20 ms gap before the blow, and the pulse itself) are served in 10 ms slices,
  each calling `Test-StopRequested`, so a STOP is answered during the pulse. The busy word is
  `purging`.
- The blow is registered in `$script:blowOpen` before its opening frame leaves. A STOP during the
  pulse sends its closing frame `00<n+12>q` through the stop core (`Send-StopBoardFrames`), and the
  stop forgets the blow only when that frame has left. The purge forgets its blow only when its own
  closing frame has left; if it did not, the blow stays registered for the next STOP, and the
  answer says so.
- The vacuum-off frame and the 20 ms gap are unchanged, and no settle delay is added to any pick or
  place.

### ⚠ Residuals
- ⚠ **A purge is a belief about the blow valve.** The head board acknowledges nothing, and the blow's
  polarity is unproven (`/api/head/valve` does not offer an on/off for it). A closing frame that
  left this PC is not a closed valve.
- ⚠ **The closing frame of a STOP is sent to the head board with the stop's other frames, and the
  stop says it was sent, not that it arrived.** If it did not leave this PC the blow stays
  registered, and the stop's record lists it as not sent.
- ⚠ **`106r` is still unproven** and no software stop is known to reach a head Z lift, as in the
  entry above. A purge turns the vacuum of its own nozzle off before the pulse, as it did before
  this change, so a purge on a nozzle that holds a part drops the part; a STOP does not turn any
  vacuum off.
- ⚠ The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is
  no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
  travel limit; racking (Y1 against Y2) is undetected; a Z height is a belief.

## 2026-10-19 (step 7) — the request loop takes every waiting request, serves STOP first, and ticks between passes

### What was wrong
- The request loop took one request at a time (`GetContext`). A STOP that had arrived behind other
  requests was served after them, in arrival order, and the loop had no periodic work of its own:
  it ran only when a request arrived.

### What changed
- Each pass waits up to 50 ms for a request, then takes every request that has already arrived (up
  to 32). A STOP or a disarm is placed first, the rest keep their arrival order, and the loop serves
  them in that order (`Get-ReadyRequests`).
- `Test-StopRequested` takes a request that the pass has taken but not yet served before it takes
  one from the listener. A request that queued behind a long handler is therefore refused as busy
  by that handler's wait, as it was before this change, and is not run after the handler.
- `Invoke-MachineTick` runs once per pass, after the requests and never inside one. It is empty in
  this build. A failure in it is recorded and the loop goes on.
- A request that throws is answered 500. If a run is active, it is also stopped as a cycle fault.
  No run is active in this build (`Test-RunActive` is false), so that stop is not reached.
- A failure taking a request from the listener is recorded, and the pass sleeps 50 ms before it
  tries again.

### What this does not change
- The stop core is unchanged: its frames, `RAPIDSTOP(2)` and the 300 ms wait before `WDOG=0` are as
  they were, so a STOP's answer comes after that wait, as in the entry above.
- A STOP that arrives after a pass has taken its batch is served by the next pass, or by a wait that
  is running. ⚠ **Corrected in the 2026-10-19 (review) entry below:** the next pass starts only after
  the requests the batch took are served, so a handler that does not watch for STOP delays it, and a
  wait takes one request from the listener per check, so a STOP behind a backlog in the listener is
  read after those ahead of it. A pass takes at most 32 requests.
- Supervision is not in this step. The tick is empty until production-cycle plan step 9.

### ⚠ Residuals
- ⚠ **A handler that does not watch for STOP still holds the server's one thread until it returns.**
  Requests queued behind it are answered only after it, or refused busy by a wait that watches.
  The STOP is served first only among the requests taken together.
- ⚠ The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is
  no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a
  travel limit (the soft limits live only in this host); racking (Y1 against Y2) is undetected; a Z
  height is a belief; and no software stop is known to reach a head Z lift (the effect of `106r` is
  unproven).

## 2026-10-19 (review of steps 6 and 7) — a request queued before a STOP is refused, not run; the waits check for STOP first

A review of production-cycle steps 6 and 7 (commits `fd6f037` and `57c5677`) found the faults below.
They are fixed in the commit "Review fixes for production-cycle steps 6 and 7". Neither commit is
rewritten: this entry, the commit body and the corrections above carry the change.

### What was wrong
- **A request that arrived before a STOP could run after the STOP was answered.** `Get-ReadyRequests`
  moved every STOP-class request (`/api/stop`, and `/api/arm` unless `on=1`) ahead of its batch. An
  arm, a datum reset, a feeder stroke or a jog queued before the STOP was therefore served after it:
  `[ARM, STOP]` could end with the machine armed and the drives enabled, and `[RESET, STOP]` could
  start the gantry homing after the STOP. The commit's tests did not catch it, because
  `test_stop_during_waits.ps1` replaced `Test-Armed` with a function that returns true.
- **The waits polled the ZMC before they read the queue.** Each `Wait-IdleServingStop` poll (`?IDLE`,
  up to 1000 ms) ran before the STOP check. With a ZMC that is connected but silent, a STOP was read
  one or two seconds late, and the board frames went out that late. A queued request was also served
  before the listener was read, so a STOP behind 10 or 30 status polls waited for each of them.
- **A STOP that arrived as the axes were seen idle** was not seen before the next move: the park's
  Y leg, and the bottom camera's light and nozzle Z move.
- **A purge whose opening frame did not leave** still said `Purge completed`. **A purge that threw**
  while its blow was open left the blow open until the next STOP.
- **A foreign request was handled differently in a wait and in the drain.** A wait served a
  cross-origin `/api/stop`, which the drain refused with 403. A disarm in a wait was recorded as a
  stop, where the drain records `operator_disarm`.
- **Documents and comments said more than was built.** The journal text said a disarm through
  `homing_watch_disarm` carries fault 902; only `homing_watch_stop` does (`journal_store.py`,
  `VIA_902`). "Within a few milliseconds" was not measured. The comment "a stop is never refused and
  never waits on anything" was false: the answer follows the 300 ms WDOG wait. The purge comments said
  the stop "closed" the blow, where a frame was only sent. The step 7 entry's "by the next pass, or by
  a wait that is running" was true only while the queue was empty.
- **The 500 was sent before the cycle-fault stop**, where plan step 7 puts the stop first. No run is
  active in this build, so the branch is not reached.
- **Smaller points.** The 50 ms sleep ran before the requests already taken were served. The tick and
  the listener's failures carried the previous request's number. The clamp and the gantry-board init
  had no stated bound. The park and camera waits returned "Stopped by the operator during homing", which
  the journal files as a homing failure.

### What changed
- **Refused, not run: superseded or busy.** A state-changing request queued before a STOP or a disarm is
  refused, and nothing it asks for runs. Which refusal it gets depends on where the STOP is when the request
  is taken. If the STOP is taken while the request is still in the queue (the drain takes both from the
  listener in one batch, for example), the request is answered `Superseded by a STOP that arrived after it -
  nothing was done.` (`Add-WaitingRequest`). If a wait takes the request while the STOP is still in the
  listener, the request is answered `Busy: the gantry is <what>. Only STOP is served until it finishes.`: a
  wait takes one listener request per check, so the STOP is taken at the next check and served there. Both
  refusals are recorded as a `refusal`; the superseded text has cause `refusal_other`, because no rule names
  it. The superseding rule does not refuse a read-only request (a GET outside `/api/`, and `/api/status`): it
  stays queued. A STOP or disarm goes ahead of the queued requests, behind the STOPs already queued.
- **The listener is read first.** Before the queue is checked, the listener's completed request is
  taken. The drain takes every request that has completed, up to 32 queued, before each request it serves
  (`Test-QueuedRequest`); each wait check takes one (`Test-StopRequested`, which also serves the STOP). A STOP that has arrived is
  therefore queued ahead of the requests it supersedes, and is served on the first check after it arrives.
- **The waits check for STOP first.** `Wait-IdleServingStop` checks the queue before each `?IDLE` poll,
  and again after an idle answer, before its caller moves. The poll gets 100 ms, not 1000 ms
  (`$script:zmcCallTimeoutMs`), so one silent poll holds the thread for 100 ms.
- **The moves after a wait check again.** The park checks before its Y leg. The bottom camera checks
  before its light and before its nozzle Z move. Each answers a STOP as the stop core does, and ends the
  request.
- **The purge reports what it sent.** `Purge sent on nozzle N (ms pulse); the head board acknowledges
  nothing.` when the opening frame left. `Purge on nozzle N: its opening frame did not leave this PC; no
  blow was sent.` when it did not. Neither says the pulse completed. Its `finally` sends the closing frame
  `00<n+12>q` while the blow is still registered, so a throw does not leave the blow open. A STOP that
  closed the blow has forgotten it, so the closing frame is not sent twice.
- **A foreign request is refused when it is taken.** A cross-origin request, a `Sec-Fetch-Site` other than
  `same-origin` or `none`, and every OPTIONS get 403 in the drain and in a wait alike. Decision (b) below.
- **The 500 follows the cycle-fault stop** (plan step 7's order), when a run is active.
- **The tick and the listener record their own identity**: route `tick`, or `listener`, and request number
  0, restored afterwards. The pass sleeps 50 ms only when the queue is empty.
- **A listener failure in a wait's take is the listener's.** `Test-StopRequested` guarded its take with no
  `try`, so a failure there was raised into the park, bottom-camera move or purge that was waiting, and was
  recorded under that request's route. It is now caught as the drain's and the tick's failures are: recorded
  as route `listener`, request number 0, and the wait goes on to its next check and its own timeout.
  `scripts/test_stop_during_waits.ps1` injects one failure during a park and checks the record and that the
  park ends `Parked at`.
- **The clamp and the gantry-board init state their bounds** in their comments: one 60 ms sleep, and at
  most 14 frames 8 ms apart.
- **The homing text is used only by the homing waits.** A park, a camera move or a purge gets
  `The operator's STOP ended the wait for <what>.`
- **Plan wording.** The plan says a request that `Test-StopRequested` takes inside a handler is returned
  by the next `Get-ReadyRequests`. It is not built that way: the wait answers what it takes (a STOP is
  served, a status poll is answered, anything else is refused busy). The next pass serves only what a wait
  left pending. The plan file is outside this repository and is not edited here.
- **Tests.** `scripts/test_stop_order.ps1` is new. It runs the real loop over a real listener with the real
  `Test-Armed`: `[ARM, STOP]`, `[RESET, STOP]`, `[ARM, feeder advance, STOP]`, `[ARM, DISARM]`, a STOP behind
  a long handler with ten polls queued, `[slow status, jog, STOP]`, and a jog with no STOP. Six of its
  checks fail on `57c5677`. `scripts/test_stop_during_waits.ps1` now times park Y and the bottom camera as
  well as park X, asserts that no Y move follows an X STOP, checks that the blow is registered when its
  opening frame leaves, and tests a ZMC that is silent on `?IDLE` with the wait's 100 ms poll. It also checks
  a cross-origin STOP and a cross-site request during a park (403, nothing sent), a STOP between the park's
  legs, between the bottom camera's move and its light, and between the light and the nozzle's Z move, a STOP
  in the idle poll with no Y leg, and the listener failure above, in every check for a whole park and for a whole
  bottom-camera move, each of which must run out its own limit (30 s and 20 s) and enter the safe state. Those two
  cases add about 51 s to each run of the test (the park 30.3 to 30.5 s, the move 20.3 to 20.7 s, in the runs that
  printed their durations). Only the lower bound of each limit is asserted; neither case asserts an upper bound.
  `scripts/test_main_loop_tick.ps1` checks the call order: the cycle-fault stop is entered before the 500 answer is
  started, by the stub's own flag; and a slow status poll's watch served no STOP, because the STOP queued with it
  is served first. The stop's `safe_state` record is written inside the real `Invoke-Stop`, which that
  file replaces, so the record is not checked there. `scripts/test_stop_core.ps1` checks that record (once per stop,
  with the caller's cause) for the other causes, such as `move_timeout`; no test runs the `cycle_fault` cause.
  `scripts/test_stop_core.ps1` pins the three busy
  texts and the purge's refusal text in the page's table.

### Decisions taken in the review, awaiting the owner's confirmation
- **(a) A disarm taken in a wait is a software stop.** A disarm (`/api/arm` with `on` not `1`) taken by a
  park, a bottom-camera move, a purge or a homing wait is recorded as `stop.software` with `via` =
  `homing_watch_disarm` and cause `software_stop`, with no fault 902. The drain records the same disarm as
  `operator_disarm`, which is not a stop. The two differ in the stop count, depending on whether a wait was
  running. This keeps the homing watch's rule from step 5 for every wait. The owner may prefer the drain's
  rule for all disarms, which would also change the homing watch's records.
- **(b) A foreign STOP is refused in a wait, as in the drain.** A foreign STOP during a wait used to stop the
  machine, and now it is refused with 403 and not carried out. The operator's own STOP is unaffected. If the
  owner wants every foreign STOP to stop the machine, the rule changes here and the journal records such a
  STOP as coming from another origin.

### ⚠ Residuals
- ⚠ **A wait takes one request from the listener per check.** A STOP that arrives behind a backlog in the
  listener is read after the requests ahead of it, one per check (every 10 ms, or per wait poll). This code
  does not bound that time. In the simulator, where the ZMC answers at once, a check came about every 10.9 to 12.7 ms
  (measured: the every-check park case wrote one record per check, 2397 to 2779 of them in 30 s, over 27 runs;
  see the journal paragraph below). The real ZMC's answer time is not measured. When a silent ZMC holds each poll to
  its 100 ms timeout, a check comes about every 110 ms (by that arithmetic, not measured).
- ⚠ **The queue holds at most 32 requests** (`readyMax`). The drain reads nothing more from the listener while
  the queue is full, so a STOP behind more than 32 requests is read when the queue has room.
- ⚠ **A handler that does not watch for STOP still holds the server's one thread until it returns.** A STOP
  that arrives during it, and the requests queued behind it, are served after it. A STOP is served first only
  among the requests taken together, and during a wait as described above.
- ⚠ **No check of the axes is race-free.** A STOP that arrives after a wait's last check and before its caller's
  move is seen after that move's first frame. The park's Y leg and the bottom camera's light and nozzle Z are
  checked once more before they are sent, but a window remains between a check and a frame.
- ⚠ **The 300 ms WDOG wait and the 200 ms owner question are unchanged, and are reported here, not decided.**
  `Disable-Drives` sleeps 300 ms after `RAPIDSTOP(2)` before `WDOG=0`, so a STOP's answer follows that wait.
  Whether the answer should come sooner is the owner's question.
- ⚠ **A purge is a belief about the blow valve.** The head board acknowledges nothing, and the blow's polarity
  is unproven.
- ⚠ **`106r` is still unproven**, and no software stop is known to reach a head Z lift.
- ⚠ **Nothing a stop sends is acknowledged.** A frame "sent" left this PC, nothing more.
- ⚠ **While the listener keeps failing, a wait cannot take a STOP.** A failed take is recorded at each check
  (about every 10 ms) and the wait goes on. No STOP can be read until the listener recovers. The park and the
  bottom-camera move end at their own 30 s and 20 s timeouts, which enter the safe state; the purge ends after
  its own pulse. This is a new way for a STOP to be late, and it is not bounded here. A STOP already in the queue
  is not affected: `Test-StopRequested` serves the head of the queue after a failed take, one request per check, so a
  queued STOP is served when it reaches the head, and a STOP is queued ahead of the requests it supersedes. Any other
  queued request is refused busy, or answered if it is a status poll.
  **The journal volume is not bounded either.** Each failed take queues one `server.exception` record (route
  `listener`, request number 0) with no `Test-JournalRate` gate, so there is one record per check. A check comes at
  least every 10 ms, so a 30 s wait writes at most about 3000 of them, and about 270 when each ZMC poll runs to its
  100 ms timeout. Once the journal queue holds 20 000 records, a `server.exception` is dropped and counted in a
  `log.gap` line instead. `scripts/test_stop_during_waits.ps1` checks one record per failed check over four checks.
  Over 27 runs of the repaired file on 2026-10-19 and 2026-10-20: the 26 logs of the scratchpad's `runs`, `final-logs`
  and `ab-logs` directories and of `final_waits_run1.log` to `final_waits_run3.log`, the verifier's `verify_runner.txt`,
  `flake_waits_1.txt` to `flake_waits_3.txt` and `v_flake_waits_1.txt` to `v_flake_waits_3.txt`, the serial run
  `serial2026-10-20_waits.log`, and the run made alone for this repair, `fix_waits_run.txt`. One of them is a run against
  a mutated server (`runs/waits_mutant_a2.txt`). Over those runs the every-check park case wrote 2397 to 2779 such
  records, and the every-check bottom-camera move wrote 1693 to 1857, one per failed check. The durations, 30.3 to 30.5 s
  and 20.3 to 20.7 s, are from the 14 runs that printed them. Each count is below the 3000 bound above.
  The standing residuals are unchanged: the E-stop is single-channel and needs a person; no EDM; no guard interlock; no controller-enforced travel limit; racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a head Z lift unproven.
- ⚠ **The 200 ms and 1.5 s limits are asserted in the simulator, and the device test list is written but has not been run.**
  `scripts/test_stop_during_waits.ps1` asserts them on the simulated clock, which is a stopwatch in that test and reads
  the real clock, with stub sends under PowerShell 7 in a sandbox. They are not yet measured on the machine, because the
  device test list that measures them is `device-tests-batches-2-3-fa.md` in the shared project folder, outside this repository; it has not been run.
- ⚠ **A delay that changes no frame or order is caught only by the first-frame limit.** Mutant M7, a 400 ms sleep before
  the bottom camera's check before the light, changes no frame and no order, so the order checks pass. On a scratch copy
  it failed on the restored 200 ms limit: its first board stop frame was 402.5 ms after the press and RAPIDSTOP(2) 402.8 ms
  (scratchpad log `mut_M7.txt`, 2026-10-20), and in an earlier run 403.2 ms and 403.5 ms (scratchpad `mut_M7_run.txt`); the
  mutant's three lines are in `mut_M7_new.txt`, and both runs' summaries read `failures: 2`. An earlier reading of 402.3 ms,
  taken before the limits were restored, is not kept: its log was overwritten.
- ⚠ The standing residuals are unchanged: the E-stop is single-channel and needs a person; there is no external
  device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft
  limits live only in this host); racking (Y1 against Y2) is undetected; a Z height is a belief.

## 2026-10-20 — ARM without a ZMC stops at the next sync (owner decision: card "ARM هم توقف کند" of 2026-10-19, 13:51, time zone not recorded)

**What changed.** When `gantry.zmc_lost_stops` is true (the default), `Sync-Hardware-State` treats a lost ZMC
connection as a stop while the machine is armed, not only while the gantry is enabled. Arming without a ZMC is
still allowed (`Invoke-Arm`). With the default, an armed machine whose ZMC is absent is stopped and disarmed at
the next sync: the feeders go to rest and halt, both vendor boards get their stop frames, and the journal records
a `safe_state` with cause `zmc_lost` followed by `zmc.connection_lost` with `gantry_was_enabled` false. The ARM
endpoint runs the same sync right after arming, so with the default an ARM with the ZMC down does not take, and
its reply is `Arm did not take. SAFE STATE: ZMC connection lost ...`. Only the connection-lost branch changed on this decision; the not-answering branch already used "armed or gantry enabled". The restart branch's gate changed later the same day, see the entry below.

**With the flag false** (`gantry.zmc_lost_stops` set to `false` in `machine-state.json`, which the owner may do),
none of this happens: the machine stays armed with the gantry off, nothing is sent, and the ARM reply is
`Armed, but the gantry is not live. Gantry NOT enabled: ZMC not connected.` That is the behaviour before this entry.

**Why.** The owner decided that, under the default, a machine must not stay armed with no ZMC in the path. Before
this change a head-only test with the ZMC unplugged could stay armed indefinitely.

**Consequence under the default.** Head-only tests with the ZMC unplugged cannot stay armed: the machine is
disarmed at the next sync, and must be armed again each time. On the ARM button the page shows the SAFE STATE line,
not the arm's own message. The journal records both the safe state and the connection loss.

**What this is not.** It is not a new safety function. The stop still does not reach the ZMC, so a move the ZMC was
running goes on until it ends or until the E-stop, which needs a person. The E-stop is still the only stop known to
reach all three controllers. Single-channel E-stop, no EDM, no guard interlock, no enforced travel limit, racking
undetected, and the vendor boards' silence all stand as recorded above. No software stop is known to reach a head Z
lift, and the effect of 106r on a lift is unproven: after a stop a lift may finish its commanded move.

**The warning it qualifies.** The ⚠ in the 2026-10-19 (later) entry, "a machine armed with the gantry off is not
stopped when the ZMC's connection is found lost", is kept word for word and qualified in place. Under the default
it no longer holds; with the flag false it still does. It is not deleted: the rule in this file, and in `CLAUDE.md`,
lets a ⚠ change on a confirmed hardware fact, and this is a software change. It stays open until the change is
confirmed on the machine.

**Tests.** `scripts/test_stop_core.ps1`: (a) the case "armed with the gantry off, connection lost", which asserted
that the machine stays armed, now asserts the stop, the disarm, one `safe_state`, and `gantry_was_enabled` false;
(b) a second sync, with the machine disarmed and the ZMC still lost, writes no board frame or ZMC command to the log
and records nothing; (c) with the flag false, an armed machine with the gantry off whose connection is lost stays
armed, with nothing sent and nothing recorded. The simulator's `Try-ConnectZmc` is a stub, so its own sends and its journal rows
(`zmc.connect_failed`) are not seen. The transition rows of a real loss are not seen either: the not-answering
path that sets the connection flag writes `zmc.not_answering`, and cases (a) and (c) set the state by hand and
skip it. These run in CI (the ps-tests job) and have not run on Windows PowerShell 5.1. Device tests 5 and 5b in
`device-tests-batches-2-3-fa.md` (the shared project folder, outside this repository) are written to measure the
default and the flag-false behaviour on the machine; they have not been run.

## 2026-10-20 (later) — the restart check also watches an armed machine with no datum (owner's choice: card "فقط مسلح", 2026-10-20 03:21 UTC)

**What changed.** The restart branch of `Sync-Hardware-State` tests `?*task` for `Task:0 Running` when the datum is set, as before, and now also while the machine is armed with `gantry.zmc_lost_stops` true (the default). Before, an armed machine with no datum was not checked. A program found running while armed enters the safe state with cause `zmc_restarted`: stop frames to both vendor boards, `RAPIDSTOP(2)` and `WDOG=0` to the ZMC, the machine disarmed, then the `safe_state` row and `zmc.program_restarted`.

**Why the gate is an OR and was not removed.** The vendor's `MAIN.BAS` runs in task 0 from every ZMC boot, so `Task:0 Running` is the normal state before arming. With no datum, a disarmed machine would record a restart at every sync. The check therefore watches a machine that is armed, or one that has a datum; a disarmed machine with no datum is not watched.

**Why a program running while armed is a restart.** `Enable-Drives` runs `STOPTASK 0` at arm, but only when the Y2 follow ratio is verified (`gantry.y2_direction_verified`, true in `machine-state.json`). After a successful arm, task 0 running means the program started after the arm.

**With the flag false**, the check still runs only with a datum, as before. An armed machine with no datum is not stopped, nothing is recorded at any sync, and it stays armed.

**Not yet seen on the machine.**
- The arm's own sync reads `?*task` after `STOPTASK 0`. If the controller has not stopped task 0 by that read, an arm would fail on its first sync with `SAFE STATE: ZMC program restarted`. Part A of device test 5c (`device-tests-batches-2-3-fa.md`, shared project folder) measures this.
- With the Y2 ratio not verified, `Enable-Drives` does not run, the vendor program keeps running, and an armed machine is stopped at the next sync with the restart text. That text then reads as a controller reboot when it may not be. This machine's configuration has the ratio verified, so the case is not expected, but it is untested. The ARM reply in that case reads `Arm did not take. SAFE STATE: ZMC program restarted (controller reboot?)`, which is not what happened. Asked of the owner on a decision card on 2026-10-20: send `STOPTASK 0` on every connected arm, keep this, or limit the armed term to a verified ratio.
- The restart check runs when the server syncs: at start, on each `/api/status` poll (the page polls about once a second while it is open), and inside request handlers. It does not run during the busy waits (park, bottom camera, homing), which answer `/api/status` without a sync, so a restart that starts during one of those waits is seen only after it. This is the same for the datum case; the armed case inherits it.
- Only task 0 is watched, and only for `Task:0 Running`. A program started in another task, from RTSys, or from an autorun outside this server is not seen by this check.
- `Enable-Drives` does not read the reply to `STOPTASK 0`. A STOPTASK that did not take would show as the restart text on the arm's own sync. The ZMC error is journaled by `Write-JournalZmcError`, not acted on.

**What this is not.** It is not a new safety function. The restart branch sends `RAPIDSTOP(2)` and `WDOG=0` to the ZMC while it is still marked connected. Whether they halt a move the ZMC was already running has not been measured, so such a move may go on until it ends or until the E-stop. Single-channel E-stop, no EDM, no guard interlock, no enforced travel limit, racking undetected, the vendor boards' silence, and the effect of 106r on a Z lift are all unchanged.

**Tests.** `scripts/test_stop_core.ps1` has seven cases for this change, with the drives on or off, the datum set or not, and the flag true or false. An armed machine with no datum and the program running stops with cause `zmc_restarted`, is disarmed, and records one `zmc.program_restarted` after its `safe_state`; the same with the gantry off. A datum-only case, disarmed with the gantry off, stops nothing and records one row with `safe_state` false. A second sync with the program still running and the machine disarmed sends and records nothing. With the flag false, armed with no datum, two syncs send and record nothing and the machine stays armed. Disarmed with no datum and the program running, as at every boot, two syncs send and record nothing. The simulator now models `STOPTASK 0` as stopping task 0. One case runs an arm (`Invoke-Arm`, then a sync) with the Y2 ratio verified and the vendor program running: `STOPTASK 0` is sent once, the arm takes, and nothing trips. Removing that `STOPTASK 0` from `Enable-Drives` makes this case fail. The armed-with-no-datum case fails against the pre-change `webui-server.ps1`. The existing restart cases use the datum and are unchanged, as are those in `scripts/test_event_log.ps1`. The full runner (`scripts/run_ps_tests.ps1`) passed under pwsh 7.4.6 in the working sandbox: 14 passed, 0 failed, both before and after the review fixes. Not run under Windows PowerShell 5.1; CI's ps-tests job runs the same runner. Not tested: an arm with the Y2 ratio unverified (decision card open).

## 2026-10-20 (later still) — the vendor boards' reports are listened to from start-up (production-cycle plan step 8)

**What changed.** The UDP listener on port 6666 (`Start-ReportListener`) now opens when the server starts, not on the first head reset. Each datagram is drained into a bounded queue (500 entries) at every pass of the main loop (`Invoke-MachineTick`) and whenever a reader asks (`Read-HeadReport`). Each report keeps the board it came from, decided by its source address against `$HeadIp` and `$GantryIp`; any other source is `other`. `GET /api/board-reports` shows the listener, the bind reason, the counts and the newest report per source. A head reset (`Invoke-HeadInit`) tries to open the listener first, and refuses at once, before any frame is sent, while the port is held. The listener sends nothing.

**Why.** The head reset waited up to 30 s for `z<n>` and `P` on a port it opened only then, so a report sent between resets was lost. Plan step 8 needs every report kept.

**Residuals, as built.**
- Port 6666 is one socket. While the vendor's own software holds it, the listener cannot open and a head reset refuses, naming the port. Nothing else changes.
- Reports are drained at each pass of the main loop and by the head reset's own wait. They are not drained during the other busy waits (homing, park, the bottom-camera move, purge). A burst larger than the OS buffer during such a wait is dropped by the OS, and this server cannot see it.
- The head reset discards reports queued before it, as before.
- A report is what a board said. The boards acknowledge nothing. `P` does not prove a move, and a `z<n>` does not prove a lift is at its home sensor beyond what the board sent.
- Which board sends the small `p` is not yet measured on the machine.
- A full queue drops its oldest report and counts it (`dropped`). The count is shown, but nothing acts on it.
- This is not a safety function, and it does not read or change the stop path. The E-stop is still single-channel and needs a person. There is no external device monitoring, no guard interlock, and no travel limit enforced by a controller or drive. Racking (Y1 against Y2) is undetected. The effect of 106r on a Z lift is unproven.

**Tests.** `scripts/test_board_reports.ps1` has 14 checks: classification; open, a held port and reopen; a held-port head reset refuses before any frame; in-order delivery; gantry and other sources kept apart; a cap of 5 with 12 datagrams drops the 7 oldest and keeps the newest 5; nothing listening does not throw; the status. `scripts/test_homing_sim.ps1` stubs the listener so the simulation does not bind 6666. Not run on Windows PowerShell 5.1. Not tested against a real board: the on-machine check is listed in `/mnt/project-files/production-cycle/plan-fa.md` (the vendor's software closed, then one head reset).

## 2026-10-20 (0201 plan, commit C5) — the calibration tab runs the camera service's plans: the page moves the gantry, Z and the lamps after one confirm

**What changed.** The calibration tab has a new card, `#vcalCard` in `webui/index.html`, with two blocks that move the machine: block 1 (the glass plate under the top camera) and block 2 (the bottom camera's map, with nozzle 1's tip over it). Each run button asks the camera service (`/api/v2/session/begin`) for a plan, and the page then executes that plan itself through the server routes that already existed: `/api/moveto`, `/api/head/z-to`, `/api/head/r` and `/api/camera/light`. `webui-server.ps1` is not changed and no route was added. Before the plan is shown, the page:
- refuses while the runner, a runner step, a hand step, another plan of this page or one of this page's own motion routines (below) is busy, and while the machine is not armed, the gantry is not enabled or there is no datum;
- checks every move against the soft limits that `/api/status` reports, with an exact copy of `vision_session.check_plan_limits` (19 shared fixtures, also run live against the Python);
- checks the fields of every op and their numbering.

A plan that fails any check is refused, never clamped, and nothing is sent. Then one confirm states the number of moves, the largest span from the start, every Z and R command, the nozzles whose height is unknown or kept down on purpose, the lamps, the number of measurements, the speed level and the residuals. It ends «دست روی E-Stop؟». After that confirm the whole plan runs without another question unless the plan itself has an ask step. Each move waits for `waitUntilStopped` (20 s) before anything else. Before each motion op the page asks the camera service whether the session is still open (`GET /session/<id>`), so a session cancelled from another window ends the run before its next move.

**A re-plan is held to what was confirmed.** A measurement may answer with `replace_remaining` or `insert`. Before any of it runs, the new rest of the plan is checked against the soft limits, the field rules and the confirmed envelope: no move further from the start than the confirmed span (0.1 µm tolerance), and no Z or R command the confirm did not list. A re-plan that fails any of these ends the run. `insert` is defined here as ops placed right after the measurement; one sent without a renumbered rest is refused (numbering). No session sends `insert` yet.

**The envelope follows the start only when the camera service moved it.** At an ask step the operator may jog to find the tip, and the next measurement carries `rejog`. The confirmed envelope is moved to a new start only when the camera service answers that measurement with `live.start_moved` (it took the gantry's position as the run's new start, `TipGridSession._accept`), and only when that new start is the position this page sent with the sample, within 0.1 µm. A `start_moved` to anywhere else, one without its target, or one on a measurement that was not a rejog ends the run (`bad_plan`, `start_moved`). A rejog measurement that fails again (a second ask) leaves the start where it was, as the session does, and the rest is held to the envelope of that start.

**How a run ends part-way.** All of the following end the run the same way: STOP, ⏹, any refusal from this page's server whatever its code (`run_busy` included), a server that does not answer, a server that answers with something that is not its state object (a plain-text HTTP 500, 404 or 403, which the page's `api()` reads as `{}`: a Z raise that fails that way is not taken as done and no gantry move follows it), a status read before a measurement that is not the server's state or says the machine is disarmed, a move that is not seen to stop within 20 s, a disarm, a refusal or timeout from the camera service, or a session no longer open. The session is cancelled and nothing more is sent: no further command, no recovery move, and no Z raise. A nozzle left down stays down. The last line names the step and lists the nozzles the commands say may be down (with the height, labelled as from the commands only) and those whose height is unknown. A lamp refusal also ends the run. Plan §6 had a lamp refusal shown and the run continued; this follows the rule that any refusal is an abort.

**A finish the page gives up on is reported as stopped, and may still be stored.** The finish (the joint fit and the record) is given two minutes. If it does not answer in that time, or the camera service is gone, the run ends as above, but the camera service's cancel does not wait for a finish already under way, so the record may still be stored and, for an `ok` verdict, activated. The page reads `/cal/active` before the finish and again after it gives up. If a new record of that kind became active, the page names it and says that the server was not given its scale, and offers a button («دادن مقیاس پیش‌نمایش به سرور»). Only that click, after a confirm, posts the scale. If nothing new is active yet, or the page cannot tell, it says so and asks the operator to re-open the tab and read the summary before `goToMarker` and the wizards.

**⏹ stops nothing that moves.** `#vcalAbort` asks the run to end after the op in flight, or cancels another window's session after a confirm. A move already commanded runs to its end. STOP is still the software stop, and the E-stop is still the only stop known to reach all three controllers.

**The camera bridges are new writers of motion-relevant settings.**
- When a record is stored with an `ok` verdict, the camera service activates it, and the page then posts that record's preview matrix to `/api/topcam/cal` (`cam_*`) or `/api/topcam/cal?cam=bottom` (`bcam_*`) without a further confirm.
- `cam_*` is what `centerOnMark` and the server's `/api/datum/recover-from-mark` move by. The second of these sets the datum from it. `bcam_*` is what the older nozzle wizard's bottom-camera centring moves by.
- A `warn` record is activated, and its matrix posted, only after «فعال کن» and a confirm. A `fail` record is never activated.
- After a finish the page gave up on, a record the camera service activated anyway is posted only by the operator's click on «دادن مقیاس پیش‌نمایش به سرور» and a confirm (above).
- «فعال کن» and that button are refused while a plan runs and while one of this page's motion routines runs: `goToMarker` centres by the camera scale at every step, and the scale is not changed under it.
- A bridge answered with something that is not the server's state is reported as not given. The page never says a scale was given unless the server answered with its state.
- At page load a matrix is posted only where the server has none (`cam_xx` or `bcam_xx` null), so the page never overwrites a scale at boot.
- The server still refuses a matrix with |det| < 1, and the page applies the same rule first.

**Other guards added with it.**
- The form will not send a Z wait under 100 ms per mm.
- The runner (`startAutoJob`, `stepAutoJob`) and the older wizards (`wizReady`) refuse while a plan runs.
- The nozzle-centre poll sends nothing while a plan runs, so the camera service is not asked for two things at once.
- The sharpness monitor of block 2 only looks. It sends nothing to the machine and pauses during a run.
- Block 2's run button and warn-note state the half-span from the form (default ±2 mm), not a fixed figure.
- This page's own routines that move the machine by themselves now run through `pageMotion()`. There are 17: the repeatability test, the 4-way runout test, `goToMarker`, `calibrateTopCam`, `centerOnMark`, `recoverDatumFromMark`, `findFid`, `readFiducials`, the move to the selected part, park, reset, homing on the switches, the move to the bottom camera, the AI nozzle-centre correction, and the three nozzle-wizard moves (`wizBottomCal`, `wizImprint`, `wizNozzleOverBottom`). Each is refused while a plan runs (it answers false, with a toast and a log line, and sends nothing). While one runs, a plan is refused before `begin` (`page_motion`, naming it). A routine that does not end keeps plans refused until it does or the page is reloaded.
- The operator's single commands are left out on purpose: the jog, the micro-jog, a typed move, the move to the board origin, the Z, R, valve, lamp and feeder buttons, and the head's Z home. The ask step needs the jog, and each of these is one command the operator makes himself.

**⚠ Residuals, as built.**
- The page does not block the jog buttons or the operator's other single motion commands during a run (listed above), because the ask step needs the jog. A move made from them is not seen until the next measurement, where the session refuses a gantry more than 10 µm from the plan's pose (`pose_mismatch`). The moves of the plan in between are still made.
- The guard between a plan and this page's 17 motion routines orders this page only. Another window, another page and anything outside the browser are not seen by it.
- The soft limits and the envelope are checked in this page and in the PowerShell host only. They are relative to this session's datum. No controller or drive enforces a travel limit.
- The vendor boards acknowledge nothing. A Z height and an R angle are what the commands say, not a measurement. No software stop is known to reach a head Z lift, and the effect of `106r` on a lift is unproven: after a stop, a lift may finish its commanded move, and block 2 leaves nozzle 1 down until the operator raises it.
- The E-stop is single-channel and needs a person. There is no external device monitoring (EDM) and no guard interlock. Racking (Y1 against Y2) is undetected.
- Moves are made at the speed level the server has. The first run of each block should be at level 1 with a hand on the E-stop. The card's warn-notes and the confirm say so.

**What this is not.** It is not a new safety function, and it does not read or change the stop path or the server's checks. Every command goes through the routes and refusals that were there before. The page adds refusals and adds nothing that bypasses one.

**Tests.** `scripts/test_vcal_page.mjs` (Node 22, no network, 193 checks; 174 at the first commit, see the review entry below) runs the VCAL block in a vm with recording stubs for `api`, `serverFetch`, `waitUntilStopped`, `fetch` and the DOM. Among them:
- a move outside the limits at step 17 is refused with no command and no confirm, and the Persian names step 17;
- `waitUntilStopped` null, a disarm, STOP during a move, STOP between ops, ⏹, an ask cancelled, STOP at an ask, `data.error`, `run_busy`, a lamp refusal, a silent server, a closed session, a camera refusal and the camera service gone each end the run with one cancel and nothing after it;
- a Z raise, a move and a lamp command each answered with `{}` (a plain-text 500), an answer with an error but no `armed`, a status read that is not the state, and one that says disarmed each end the run with nothing after, and no gantry move follows the failed Z raise;
- re-plans over the limits, over the confirmed span, with an unconfirmed Z or R, and an insert over the limits or without renumbering are each refused before any of them runs;
- the tip-grid run is driven by a simulator of `TipGridSession` (the ask, the jog, `start_moved` and the re-plan from the new start): the rest runs within the confirmed ±2 mm of the new start; two asks with a jog before each complete; a `start_moved` to another position, without its target, or on a measurement that was not a rejog each end the run;
- the runner, a hand step and a second plan are refused before `begin`; not armed, gantry not enabled and no datum are each refused before `begin`, the last two with the line naming them; the confirm names the nozzles of unknown height; a negative Z depth is refused before the confirm;
- the runner and a hand step refuse during a run with their toast and never enter `prepareRun` or `handStepOnce` (with a positive control that they do when no plan runs);
- each of the 17 routines refuses during a run and sends nothing; in the booted page a plan clicked during a park is refused, naming the park; «فعال کن» and the bridge button refuse beside a routine; every routine code has a Persian name, and nothing in the page calls a routine's body except through `pageMotion()`;
- a finish that times out: a record activated meanwhile is named and no scale is posted until the operator's click and confirm; nothing new active, or `/cal/active` unreadable, are each said;
- a bridge answered with something that is not the server's state says so;
- block 2's button and warn-note follow the half-span field;
- the bridges post at activation, after «فعال کن», and at boot only where the server's scale is null;
- the poll, the runner and the wizards are guarded during a run;
- every button that leads to `vcalRun` carries `data-motion` and sits beside a `.warn-note` that states every residual;
- `VISION_FA` covers every reason in `vision_session.REASONS`, and a hostile string in any detail field comes out escaped in every message.

26 mutants of the page (scratchpad `mut-c5-fix/`, each removing or loosening one of the checks above, or one of the guards) are each caught by these tests. `scripts/test_page_stop.mjs` still passes. Both run under `scripts/run_ps_tests.ps1`. Not run in a browser and not run on the machine.

**Not built.** Plan §6's head-board wait for R (`r_ms_per_step`, 0.3) is not a field of this card. No C5 session takes it: `vision_session` has no such parameter, and neither of its C5 plans (the plate, the tip grid) emits an R command. It belongs to the axes kind of commit C6. A field that changed nothing would read as a setting that does.

## 2026-10-20 (0201 plan, commit C5, review) — a move must end where it was sent; the head reset and the all-Z-up join the page's routines; a stale active record and an unconfirmed lamp are refused

**What the review changed**, in `webui/index.html`, and in `vision_session.py` for its docstrings only.
- **A move must end where it was sent.** After `waitUntilStopped` returns, the page compares the status X and Y with the move's target. A difference of more than 0.01 mm (`VCAL_REACH_TOL_MM`, the tolerance of `vision_session`'s own pose check), or a status without numbers, ends the run with `move_not_reached`, and nothing more is sent. Before this, a status read from before the controller started the move could let the next op run from the old point.
- **A re-plan may not switch on a lamp the confirm did not list.** It is refused as `unconfirmed_light`, as an unconfirmed Z or R already was. Before this, a re-plan was held to the confirmed Z and R commands and to the envelope, but not to the lamps.
- **The head reset and the all-Z-up are routines of this page.** `zHomeBoard` (the head reset: the parameters and `101w`, which moves the Z lifts) and `allZUpMaster` (the twelve Z commands behind «▲ همهٔ نازل‌ها بالا») now run through `pageMotion()`, and the all-Z-up button carries `data-motion`. Neither was guarded at the first commit. The page now has 19 routines.
- **The active record is read again where it matters.** After a finish, an activation and a bridge click, the page asks `/cal/active` afresh instead of sharing a request already in flight. Only the last request issued sets `VCAL.active`, so a slower answer to an older request cannot replace a newer one. Before this, a load that was in flight before a finish could decide which record's matrix the bridge posted.
- **An ask that waits off the calibration tab says so.** A toast says that the plan waits for «ادامه» or «لغو» on that tab and sends no motion until then. The toast hides after 7 s. The page sets no timeout on an ask.
- **Tests for paths that already existed.** The |det| ≥ 1 rule of the bridge (sign free, as the server's), the boot that posts no bridge where the gantry configuration is absent, the escaping of the server's refusal text, the R bound (100000 accepted, 100001 refused, through `vcalValidatePlan`), and STOP during a wait op were in the code at the first commit with no test of their effect. They are tested now.
- **Python docstrings.** `plan_plate` and `plan_tip_grid` now state in full the two residuals they left out: no controller or drive enforces a travel limit, and no software stop is proven to reach a head Z lift (the effect of `106r` on a lift is unproven). `scripts/test_vision_core.py` checks six residual sentences in both docstrings, after whitespace is folded.

**Corrections to the 2026-10-20 (0201 plan, commit C5) entry above.** It counted 17 routines; there are 19, and it listed the head's Z home among the single commands left out, which was wrong: the head reset is a routine. It said a re-plan is held to the confirmed Z and R commands and the envelope; it is held to the lamps too. Its test count was 174; it is 193 (updated in place there, with a note). Its residuals are unchanged.

**⚠ Residuals, as built.** They hold for every move, plan and routine on this page.
- The E-stop is single-channel and needs a person. There is no external device monitoring (EDM) and no guard interlock. Racking (Y1 against Y2) is undetected.
- No controller or drive enforces a travel limit. The soft limits are checked in this page and in the PowerShell host only, relative to this session's datum.
- The vendor boards acknowledge nothing. A Z height and an R angle are what the commands say. No software stop is proven to reach a head Z lift, and the effect of `106r` on a lift is unproven.
- The reach check reads the controller's reported position, rounded to 1 µm, and nothing measures the gantry a second time. A controller that reported the target while the gantry was elsewhere would pass the check.
- STOP is still the software stop, and the E-stop is still the only stop known to reach all three controllers. The page does not block the jog or the single commands during a run, and the routine guard orders this page's own loops only.
- A plan that waits at an ask has no timeout. The page sends no motion while it waits, but the operator's jog still moves the gantry, and the routines and other plans stay refused until «ادامه» or «لغو» is pressed on the calibration tab.

**Not verified.** Nothing was run on the machine or against a camera, and the page was not run in a browser. Windows PowerShell 5.1 was not run. Python 3.8 was only compile-checked, since its OpenCV and NumPy are not installed here.

**Mutants.** Sixteen new mutants of the page, one per fix or guard above (scratchpad `c5-mut/mutate.mjs`), are each caught by `scripts/test_vcal_page.mjs`, and the new test file fails on the page at HEAD. The 26 mutants of the first commit (scratchpad `mut-c5-fix/`) were run again on this page and are each still caught.

## 2026-10-20 (0201 plan, commit C6) — block 3 lowers each nozzle in turn over the bottom camera, turns it, and writes the offsets it finds to the nozzle file

**What changed.** The camera service has a third session kind, `axes` (`vision_session.plan_axes` and `AxesSession`), and the calibration card has block 3, `#vcalB3` in `webui/index.html`. The page runs it like blocks 1 and 2: one plan from `/api/v2/session/begin`, one confirm, then the server routes that already existed (`/api/moveto`, `/api/head/z-to`, `/api/head/r`, `/api/camera/light`). The one thing it does that blocks 1 and 2 do not is to **write**: an `ok` result goes into `nozzle-calibration.json` through `/api/calibration/apply-offsets` (section 23b of `webui-server.ps1`, unchanged). The plan:
- turns the lower lamp on. Every nozzle the status believes down is raised first and waited for, except nozzle 1 when it is in the run.
- measures nozzle 1 first, where the gantry stands and at the depth the operator set by hand (`z_ref`, its commanded Z). It is refused (`ref_focus_not_set`) when no head reset has homed the nozzles, when nozzle 1 is not down, or when it is too shallow for the sweep. It is also refused (`nozzle_unhomed`, `reference`) when nozzle 1 is one the last reset did not home.
- puts every other nozzle at `G − (seed_n − seed_1)`. The seeds are the offsets in the nozzle file the page sends. A nozzle with no offset there is refused (`nozzle_no_offset`), so no station is guessed. `G` is the start until nozzle 1's axis (`g_1*`) is measured. After that the later stations follow `g_1*`, but only by up to 2.0 mm per axis. The page asks for 2.0 mm and refuses a session that answers with any other figure.
- runs the same sequence for each nozzle:
  1. the gantry move, made with every nozzle up;
  2. Z down to `z_ref`;
  3. a measurement that finds the tip;
  4. a focus sweep from `z_ref − 1.0` to `z_ref + 0.5` mm in 0.25 mm steps. It never goes deeper than `z_ref` plus the window, and a window over 1.0 mm is refused;
  5. Z to the sharpest depth, never deeper than the sweep went;
  6. eight views of the tip, with R turned 7 × +800 steps between them;
  7. R turned −5600 (net 0) and a closure view;
  8. Z to 0.
- waits, before every gantry move, until every nozzle is up and for 300 ms + `z_ms_per_mm` per mm after the raise. Plan §5.1 asked for this only before moves longer than 2 mm.
- skips a listed nozzle that the last reset did not home. It is never lowered.
- raises a nozzle whose sharpest view is at either end of the sweep, sets it aside (`focus_not_found`) and goes on with the next one.
- ends the run (`z_not_moved`) on a sweep whose sharpness hardly changes, because the head board did not move Z.
- asks when a tip is not in the image where expected. The operator jogs it into view and presses «ادامه». A tip lost later in the run ends the run.

**What the page checks before anything runs, and again on every re-plan.** It applies the checks of blocks 1 and 2: the soft limits, the fields, `GET /session/<id>` before each motion op, and every way a run ends. Block 3 adds its own twins of what `plan_axes` promises:
- at every gantry move every nozzle is up, judged from the heights the status reports and the commands since (`down_at_move`);
- the waits since the last raise cover 300 ms + 100 ms per mm, the least the form allows (`raise_not_waited`);
- every nozzle's R commands add up to 0 (`r_net`);
- the session uses the 2.0 mm that the page asked for (`recentre_mm`).

A re-plan has two further limits:
- a gantry stop must be within 2.0 mm per axis of a stop the confirm listed;
- a Z that the confirm did not list must lie between 0 and the deepest depth the confirm sent **that** nozzle to, which is where the sweep's focus goes.

R commands stay exact. Each failure ends the run before any of the new plan is sent.

**The writer.** For an `ok` verdict the camera service activates the record. The page then writes it without a further confirm, as the one confirm said it would:
1. It reads the record back from `GET /api/v2/cal/record/<id>`. It uses the record only if it still hashes to its id and is the record that was asked for.
2. It checks the proposal field by field (`vcalOffsetsBody`): the `nozzle_1` frame, nozzle 1 at exactly 0, 0, finite numbers within 1000 mm, nozzles 1..12, and a whole, non-negative `focus_z_steps`.
3. It POSTs `{record_id, offset_frame: "nozzle_1", datum_id, bottom_camera_center: g_1*, nozzles: {n: offset, focus_z_steps, wobble_um, wobble_phase_deg}}` to `/api/calibration/apply-offsets`, once.
4. It reads the file back (`loadCalibrationData`).

A `warn` result is written only after «ثبت آفست‌ها در فایل نازل‌ها» and a confirm. That confirm names the nozzles, the centre, the focus consequence and a datum that changed since. The click then activates the record and writes it. The click is refused:
- while a plan runs;
- while one of this page's motion routines runs (move-to-bottom-cam reads these offsets);
- while another write is in flight.

A `fail` result is never written. A run without nozzle 1 writes nothing (`reference_nozzle_missing`). A refused write, an answer that is not the server's, or a record the camera service could not be asked for writes nothing, says so, and offers the same button again. A record that no longer verifies, or whose proposal fails a check, writes nothing, and no button is offered for it.

**What a write changes on the machine.**
- `bottom_camera_center` becomes `g_1*`. Move-to-bottom-cam aims every nozzle from it.
- Each nozzle written with `focus_z_steps` becomes `calibrated`. From then on, **move-to-bottom-cam lowers it to that depth on its own**. Before, only nozzles marked calibrated by hand were lowered, so after a B3 run more nozzles are.
- The old wizard (step 1 imprint → `top_link`; step 2b and the hand «ذخیره» for nozzle 1 → the centre; nozzle n → centre − its position) was already in this frame (e19cbcf) and is unchanged. It is now tested.

**⚠ Residuals, as built.**
- **A nozzle is lowered before its tip is seen.** Each later nozzle goes down to `z_ref` at a station computed from the nozzle file's offsets. If that offset is far wrong, it goes down beside the bottom camera, onto whatever is there. Nothing checks the seed before the Z-down. The confirm and the warn-note say so.
- **The jog at an ask is made with that nozzle down** at nozzle 1's hand-set depth. Nothing sees the jog. The E-stop is the only stop.
- **The page's down-at-move and raise-wait checks are on beliefs.** The head board acknowledges nothing. A raise that was sent counts as done after its wait. A nozzle the last reset did not home counts as unknown, not as down: the confirm names it, and nothing can raise it.
- **R is commanded with no feedback.** "Net 0" is a sum of commands. A lost step leaves the nozzle's angle off without any sign.
- **A run that ends part-way leaves the nozzle being measured down.** That covers `z_not_moved`, a tip lost, STOP, ⏹, a refusal or the camera service gone. There is no recovery raise, as in blocks 1 and 2.
- **A run that ends part-way leaves R where it was last sent.** R is left at the last angle sent, up to 7 × 800 steps from zero. No R return is sent, and nothing moves R back. The return to net zero (−7 × steps) is sent after the eighth view and before the closure view, so a run that ends before it has R at its last angle, and the run's end is not a return to the start.
- **The Z depths are in mm of a scale nobody has measured.** Every depth in B3 (`z_ref`, the sweep, the focus) is in mm from `z_pulses_per_mm` of the status. Without that value the plan is refused (`z_scale_unknown`), and the plate and tip-grid raises, which had assumed 100 pulses/mm, are refused the same way. The server always sends the value: when the head configuration does not hold it, `webui-server.ps1` uses **100.0** (line 1714, read at line 1866). That number is read from the configuration and checked by nothing - it is the open Z-lift scale item in the project brief - so a wrong scale puts each depth at some other height than its number says.
- **The turn floor is a decision.** A tip counts as turned only when its views describe a circle and move at least `AXES_TURN_FLOOR_UM` = 3 µm (`_turned`). The camera's tip-centre noise is measured nowhere on this machine. In a scratch run on the rig's bottom-camera geometry (200 trials of 8 views of a still tip, not committed) the spread was 0.34 µm median and 0.53 µm at most. So a real runout under 3 µm reads as not turned, exactly as a dead R does. Nobody has chosen the floor against the real camera.
- **The automatic write makes later motion automatic.** After it, move-to-bottom-cam lowers the written nozzles to the measured focus by itself, open loop: Z is a belief, and no software stop is known to reach a Z lift. The new `bottom_camera_center` is relative to this session's datum. A later Home that does not land in exactly the same place shifts it for every nozzle. The warn click's confirm says when the datum has changed. The automatic write is made in the same session, so it does not.
- The thresholds behind the skips and aborts are decisions, not measurements: a flat sweep is under 5 % change, a settled sharpness is within 3 %, the window is at most 1.0 mm and the stations may follow by at most 2.0 mm.
- As for blocks 1 and 2, and for every move here:
  - the E-stop is single-channel and needs a person;
  - there is no external device monitoring (EDM) and no guard interlock;
  - no controller or drive enforces a travel limit, and the soft limits are host-only and relative to this session's datum;
  - racking (Y1 against Y2) is undetected;
  - the vendor boards acknowledge nothing;
  - the effect of `106r` on a Z lift is unproven.

**What this is not.** It is not a new safety function. It changes nothing in the stop path, in the server's checks or in `apply-offsets`. It adds a writer of the nozzle file and the refusals listed above.

**Tests.**
- `scripts/test_vision_core.py` (pure): `plan_axes` covers the lamp and raise first, Z up and waited for before every move, net R 0, every nozzle up at the end, no Z deeper than `z_ref` + the window, the sweep, the skip of an unhomed nozzle, the run without nozzle 1, the stations from the seeds, and the refusals. Also tested: `nozzle_axis` through a mirrored map, and `propose_offsets` (nozzle_1 frame, a skipped nozzle, no nozzle 1). The docstrings of `plan_axes`, `axes_nozzle_ops`, `AxesSession` (and its `on_measure_failure`, the jog) and `propose_offsets` each name every standing residual, checked word by word.
- `scripts/test_camera_v2.py` (FakeRig, real HTTP on loopback): B3 end to end. It covers:
  - the axes, runouts and foci recovered;
  - the proposal equal to the truth in the nozzle_1 frame;
  - every nozzle up before every move, net R 0 and nothing deeper than the window, on the rig;
  - the ask with a jog;
  - `focus_not_found`, the run without nozzle 1, `z_not_moved` on a rig that ignores Z, and the refusals before begin.
- `scripts/test_vcal_page.mjs` (311 checks, after the review entry below) runs the page against a twin of `AxesSession`. Each comment above the block-3 functions that move the machine or write the nozzle file (`vcalEnvelope`, `vcalCheckEnvelope`, `vcalAxesMoveCheck`, `vcalAxesAfterFinish`, `vcalAxesWrite`, `vcalApplyOffsets`, `vcalAxesAccept`) is checked for every standing residual. The twin's plan, re-planned tail, followed stations, `axes_params` and `propose_offsets` are checked op for op against this checkout's Python when an interpreter is at hand. The checks include:
  - an `ok` verdict POSTs apply-offsets exactly once, after the record is read back, with `offset_frame` `nozzle_1`, nozzle 1 at 0, 0 and the centre `g_1*`, then reads the file back;
  - a `warn` verdict POSTs nothing until the click. A declined confirm posts nothing. The click activates and then writes once;
  - a fail, a run without nozzle 1, an unactivated ok, an unverified or mismatched record, and a proposal with nozzle 1 off 0 each write nothing. A refused or silent write offers the retry;
  - 20 malformed proposals are refused by `vcalOffsetsBody`;
  - for the commands the page actually sent: at every gantry move every nozzle was up and waited for, each nozzle went down only at its station, and R was turned only at focus, net 0;
  - a plan or re-plan with a nozzle down at a move, a raise not waited for, turns that do not sum to 0, a focus deeper than the sweep, a Z for a nozzle never confirmed, stations followed by 2.5 mm, or another `recentre_mm` is refused, with nothing of it sent;
  - `z_not_moved` and «لغو» at the ask each end the run, naming the nozzle that may be down;
  - the old wizard and the hand calibration write in the nozzle_1 frame (imprint → `top_link` only; nozzle 1 → the centre, its own offset left at 0, 0).
- An earlier count of seven page mutants in this entry was not re-verified on 2026-10-20 and is not relied on; the page faults actually planted and caught are in the next bullet. None of this was run in a browser or on the machine.
- **Predates the review entry below, and not repeated.** The next bullet was run before the review changed `plan_axes`, `AxesSession`, `nozzle_axis`, `_expected_px` and the page's writer. It says nothing about the code as it now stands.
- Checked again on 2026-10-20 against scratch copies, never the worktree: five planted faults in `plan_axes` (no Z raised before a move, a sweep one step past the window, the sign of d_n flipped, an unhomed nozzle not skipped, R not netting 0), four in the page's writer (a warn written without the click, an ok written twice, a click written without its confirm, nozzle 1 not required at 0, 0) and two in `AxesSession` (`z_not_moved` and `focus_not_found` disabled) were each caught by the suite that covers it.
- `scripts/test_calibration_file.ps1` checks that the comments above `/api/calibration/apply-offsets` and `/api/calibration/move-to-bottom-cam` name the standing residuals; a `106r` dropped from either one fails it.

**Not built.** The canvas of blocks 1 and 2 has no counterpart in block 3. Its stops are a handful of stations, and the table of old and new values is what the operator reads.

## 2026-10-20 (0201 plan, commit C6, review) — no Z depth is planned at an assumed 100 pulses/mm; a tip that does not turn is not measured as centred; R's residual is stated

**What changed.**
- **The Z scale is never assumed in the planners.** `plan_axes`, `_raise_ops` and the tip grid refuse with `z_scale_unknown` (409) when the status has no positive `z_cfg.z_pulses_per_mm` (missing, zero, negative, a string, a boolean, not finite). Before, they used `or 100.0`: `_raise_ops` (committed at C5) raised before every plate and tip-grid move on that guess, and `TipGridSession` (C5) converted its Z with it. Nothing is sent when refused. A plan with every nozzle up needs no scale, so no run is refused for lacking one when nothing is down.
- **A tip is turned only when it is seen to turn.** `nozzle_axis` reports `tip_spread_um`, the largest distance of a view from the mean of the views. `_turned` needs a circle (fit `circle`, not `mean`) and a spread of at least `AXES_TURN_FLOOR_UM` = 3 µm. Otherwise nozzle 1 ends the run (`r_not_turned`, an abort), with R back at net 0 and nozzle 1 left down, and the gantry is not sent to any other station. Any other nozzle is skipped with `r_not_turned`, its planned Z-up still runs, and it gets no offset. The verdict then has an `r_turned_<n>` check for each such nozzle, which fails, so the run is `fail` and the page writes nothing from it. `propose_offsets` leaves out a nozzle whose fit is `mean`, and proposes nothing when nozzle 1's fit is `mean`. A still tip therefore never writes a runout of 0 µm with an axis at the tip.
- **The later stations' expected pixel.** `AxesSession._expected_px` moves the first measured tip's pixel by J for the gantry's move from that tip's own G (the G of its station plus its seed relative to nozzle 1). It was wrong when the reference was not nozzle 1: a run of nozzles 3 and 4 looked J × their seed difference away from where the tip was. It changes where a tip is searched and when the ask step is raised; it moves nothing.
- **The page.** `vcalAxesAccept` names a record id that is not a nozzle_axes record instead of returning without a word, and refuses a second press while one write is in flight (`VCAL.offsetsBusy`, cleared in `finally`). The B3 finish summary names the nozzles whose R did not turn. `VISION_FA.r_not_turned` says for block 3 whether nozzle 1 stopped the run or the nozzle is set aside. The `nozzle_no_offset` remedy points at the nozzle wizard (nozzle 1 centred and the camera's place recorded, then the nozzle), and says the factory value is not measured and not used.
- **The wording of R's residual** in `plan_axes`, `AxesSession` and the B3 warn-note: a run that ends part-way leaves R at the last angle sent, with no R return.

**Residuals, as built.**
- **The Z scale is the server's default when the file omits it**, 100.0 (`webui-server.ps1` line 1714). The planners refuse only when the status does not carry a positive value; this server always carries one. Every B3, plate and tip-grid depth stays in mm of a scale this project has not measured.
- **The turn floor is a decision, not a measurement** (see the C6 entry above). A real runout under 3 µm, and a dead R, read the same way and are both set aside or ended.
- **R is left where the run stopped.** Its last angle is kept on any part-way end, and nothing moves it back. A nozzle the run leaves down stays down until the operator raises it.
- **The later stations still come from the nozzle file's seeds.** A seed far wrong puts a nozzle down beside the bottom camera before its tip is seen (C6 entry). Nothing here checks the seed.
- As for every move here:
  - the E-stop is single-channel and needs a person;
  - there is no external device monitoring (EDM) and no guard interlock;
  - no controller or drive enforces a travel limit, and the soft limits are host-only and relative to this session's datum;
  - racking (Y1 against Y2) is undetected;
  - the vendor boards acknowledge nothing, so every Z height and R angle is what was sent;
  - the effect of `106r` on a Z lift is unproven.

**What this is not.** It is not a new safety function. The stop path, the server's checks and `apply-offsets` are unchanged. The Z-scale refusal and the turn check refuse some runs earlier than before, and they do not stop a machine that is already moving.

**Tests** (all pass under python3 3.13 and OpenCV 4.10, the page under node, and the full `scripts/run_ps_tests.ps1` under pwsh 7):
- `scripts/test_vision_core.py`, 130 checks: the Z-scale refusals (seven bad values, and a scale of 250 per mm giving 2.4 mm); `_raise_ops` with and without a scale; the `_turned` truth table, the 3 µm boundary included; a still tip (fit `mean`, spread 0) and an 18 µm runout (spread 18 µm); `propose_offsets` leaving out a mean nozzle and proposing nothing for a mean nozzle 1; `_expected_px` with a reference that is not nozzle 1; the words on R's residual in the docstrings of `plan_axes` and `AxesSession`.
- `scripts/test_camera_v2.py`, 196 checks, on the FakeRig over HTTP: `beyond_limit`, where the shift equals the rig's truth and nozzle 3 is still found; `r_not_turned` on nozzle 1 (nothing stored, R at net 0, nozzle 1 down, no move to nozzle 3); `r_not_turned` on nozzle 3 (skipped, verdict `fail` on `r_turned_3`, nothing activated); `not_settled` on a swinging sharpness, with the page's cancel ending the session; `_sharp_spread`; the tip-radius guard; begin refused with `z_scale_unknown` for axes, the tip grid and the plate.
- `scripts/test_vcal_page.mjs`, 311 checks: the two-press guard (one confirm, one POST, the flag clear after either path); the refused id line; the B3 table and summary for a nozzle set aside on `r_not_turned`; `VISION_FA.z_scale_unknown`, `r_not_turned` (block 3 for nozzle 1 and for another nozzle, and the old text without block 3's fields) and `nozzle_no_offset`.
- `scripts/test_calibration_file.ps1`: the comments above `apply-offsets` and `move-to-bottom-cam` still name every standing residual (checked, not changed).
- The full PowerShell and page suite: 16 suites, all pass.

**Not verified.** Nothing ran in a browser or on the machine. The 3 µm floor and the Z scale are not measured against the real camera or the head. Windows PowerShell 5.1 was not run. The mutant results in the C6 entry above predate this review and are not claimed for this code.

## 2026-10-21 (0201 plan, commit C7) — a part on the nozzle is checked from three views, its R scale is measured before it turns, and the verdict is kept as evidence

**What changed.** The camera service has three more session kinds in `vision_session.py`: `part`, `part_turns` and `part_verify` (`PartSession`, `PartTurnsSession`, `PartVerifySession`). The calibration card has two blocks: block 4, `#vcalA`, for a part on the nozzle, and block R, `#vcalR`, for the R test, in `webui/index.html`. The page runs them as it runs blocks 1 to 3: one plan from `/api/v2/session/begin`, one confirm, then the existing routes (`/api/moveto`, `/api/head/z-to`, `/api/head/r`, `/api/camera/light`). The one new command is the vacuum-off of 💨, `/api/head/valve?nozzle=n&type=vacuum&state=0`, which moves nothing. The plans:
- **part** (📷, disposition `evidence`). The lower lamp goes on. Every nozzle the status believes down goes up and is waited for. The gantry goes to the bottom-camera station, `bcc − off_n`, unless it is already within 0.05 mm of it. Nozzle n goes to focus − T for its package. Then three views, with R turned +S90 between them, where S90 = round(90·|k_R|) from the active R record. With no R record it is 1600 steps, flagged `k_r_assumed`. The finish runs `part_from_views`, then `place_correction` with the signed k_R, then `correction_bounds_ok` against the expected angle. The verdict is stored as evidence (`pick_verify` or `pick_reject`) with the three crops, v, θ, the correction, σ, the checks, the calibration ids `{bottom_map, r_cal}`, the datum id and `scale_source: gantry_commanded`. Nothing is activated. A reject carries no correction in the answer.
- **part_turns** (🔄, disposition `record`). The part at eight angles: one view, then seven turns of the chosen steps (400 to 1000, a whole number) with a view after each, then −7 steps back (net 0), then a closure view. `r_scale_from_turns` gives the R record (`r_cal`: signed k_R, angle rms, closure, backlash) and the centre repeatability. The record activates itself when its verdict is ok, as blocks 1 to 3 do.
- **part_verify** (⟳ and ↔, disposition `report`). R is turned by the correction (`r_steps`), then an angle and a centre are measured, the gantry moves by `gantry_add` and back, and a centre is measured for |m4 − a|. The gantry move is bounded at 0.4 mm (`PART_VERIFY_MAX_MM`) and R at 1700 steps (`PART_R_STEPS_MAX`). It stores nothing and corrects nothing.

The `page` executor is the one the card uses. The `server` executor is refused without a measured k_R (`r_cal_missing`), so the server never has to assume which way R turns. None of the three plans has an ask step: a part that is not seen ends the run with its reason. ⟳ runs part_turns first when no R record is active, then checks the part again with that record, so a correction made with the factory figure is never the one turned. ↔ repeats only the XY test after a turn, with 0 R steps and no rotation. 💨 is refused while a plan of this page is running, because a part let go in the middle of a plan's moves would drop onto the machine.

`camera_service._prune_images` now keeps the image and the crops of every non-ok row, so a reject's evidence is not pruned along with a shared image.

**The residuals, for every move these make** (the same words as block 3's warn-notes):
- the E-stop is single-channel and needs a person: nothing stops this machine automatically except software that may itself have failed;
- no external device monitoring (EDM);
- no guard interlock;
- racking (Y1 against Y2) is undetected;
- no controller or drive enforces a travel limit: the soft limits live only in the PowerShell host, relative to this session's datum;
- the head and gantry boards acknowledge nothing, so every Z height and R angle is what was sent, and no software stop is proven to reach the head board's Z lifts (`106r`'s effect on a Z lift is unproven);
- a part held at focus − T is lowered by a belief about the nozzle's height. A run that ends part-way leaves the nozzle down and R at its last angle sent, and nothing raises it.

Block R's warn-note names racking (Y1/Y2), EDM and the E-Stop, as block 4's does. The page test checks that every comment above the four functions that move the machine (`vcalPart`, `vcalPartRotate`, `vcalPartXY`, `vcalRCheck`) states every residual word.

**What this is not.** It is not a safety function, and it applies no correction. There is no pick-and-place cycle yet, so nothing reads a `pick_verify` row, and there is no apply-to-placement button. The R record it may activate is a calibration write, automatic when its verdict is ok. The 1600-step fallback is a flagged guess, not a measurement. A part check that the camera ends part-way writes no evidence row, since a verdict exists only when the finish is reached. The 5 µm and 1° recovery bounds in the tests are the FakeRig's, not the camera's.

**Tests:**
- `scripts/test_vision_core.py`, 154 checks: under python3 3.13 and under Python 3.8 with OpenCV 4.8.1, both pass. The C7 checks cover the `correction_bounds_ok` skew against `expected_deg`, the `plan_part` refusals, the part_turns and part_verify plans and their bounds, and `r_scale_from_turns` for eight views with either sign of k_R.
- `scripts/test_camera_v2.py`, 237 checks, on OpenCV 4.10, on the FakeRig over HTTP: a part held at a set offset is recovered to within 5 µm in v and 1° in θ; part_verify leaves the XY residual under 5 µm; part_turns recovers k_R with its sign to within 0.5%; a dropped second R datagram gives `r_not_turned` (a `pick_reject` row, its crops kept); a part that slides 0.1 mm between views gives `views_disagree`; an off-axis part at 0.3 mm gives `off_axis`, no correction, and a reject; a tombstone or an empty nozzle gives `terminals_not_found`; no bottom map gives `no_bottom_map`; the server executor without an R record gives `r_cal_missing`; the evidence pruning keeps every crop of a reject.
- `scripts/test_vcal_page.mjs`, 339 checks, under node against stubs: ⟳ with no verified R begins part_turns, then a fresh part check, then part_verify, in that order, and with a verified R begins no test; a reject sends no part_verify and shows no correction, even when the answer carries numbers; ↔ is refused before a turn and afterwards repeats the XY move with 0 steps and no rotation; 💨 sends one valve command and is refused while a plan runs; a silent answer to 💨 is said to be unknown; the target from a component is 30 (mirrored 150, flipped −30, fiducial 40, wrapped to −170); the part's live lines; the canvas is drawn from the stored crop in the page's own tokens and not at all without them. Three mutants of the page (the R-first branch removed, a reject showing its correction, the release guard removed) each fail the new checks.
- `scripts/test_evidence_archive.py`, 18 checks, under OpenCV 4.10 and Python 3.8.
- The full `scripts/run_ps_tests.ps1` under pwsh 7: 16 suites, all pass (the page suites included, `test_vcal_page.mjs` among them).

**Not verified.** Nothing ran in a browser or on the machine. The page has not been clicked through, and the part figures come from the FakeRig and from stubs. The 1600-step fallback is unmeasured. Windows PowerShell 5.1 was not run; pwsh 7 was. The placement line («جای‌گذاری») of plan0201 section 6 is not built, because there is no pick-and-place cycle to put it in.

## 2026-10-21 (0201 plan, commit C7, review) — a correction part_verify cannot take is a reject; ⟳ never turns a part twice or on a check that did not measure a verified R; ↔ repeats the turn's own angle

**What changed.** This supersedes two sentences of the C7 entry above: its ↔ line («0 R steps and no rotation») is wrong, since ↔ now sends the turn's own angle with 0 R steps; and its tests counts are replaced by the counts below.
- **A correction part_verify cannot take is a reject.** `PartSession._finish` runs `_verify_move_check` after `correction_bounds_ok`. A gantry add over `PART_VERIFY_MAX_MM` (0.4 mm) or R steps over `PART_R_STEPS_MAX` (1700) gives a reject with `part_move_too_large` and `in_check: true`. Before, a check could say ok for a correction that part_verify then refused, so the operator saw a pass with no move that could follow it.
- **An ok check keeps its bounds detail.** The move check returns no detail for a move inside its limits, and that empty result replaced the skew's detail (its basis and figure) in the answer's `bounds`. Only a refusal replaces the detail now.
- **A turn is taken only at the R angle the check measured.** The part check records the R angle it was seen at (`r_steps_at_check`, from view 2). `PartVerifySession` refuses a turn (`r_steps` other than 0) with `pose_mismatch`, `why: r`, when R now differs from that angle by more than `PART_R_POSE_TOL_STEPS` (2), or when R cannot be read. A 0-step verify (↔) turns nothing, so it is not checked for this. `part_verify_params` requires `r_steps_at_check` as an integer and refuses a part without it (`bad_request`); it never guesses 0.
- **A turn needs a measured, active R record of its own.** `r_cal_missing` with `why: turn` covers a check made with the factory figure (`k_r_assumed`), a check whose `r_cal_id` is not the active record, and a turn with no active record.
- **A reject carries no correction in its answer.** `camera_service` nulls the correction keys (`PART_CORRECTION_KEYS`) in the answer to a non-ok part session. The evidence row keeps them, so the record shows what the check computed.
- **Evidence writes share one lock.** `_save_pick_evidence`, `_save_calibration` and `_prune_images` each hold `_store_lock` for the whole write. A prune waits for a writer and cannot delete a crop that is being written. The uncommitted C7 code took the lock twice on one thread: the outer call, then the body it called, which took it again. `_store_lock` is not re-entrant, so the first calibration finish or part check would have waited for itself forever. The calibration probe hung there, and the inner acquires are removed; the two bodies now say the caller holds the lock. Found by running the probe, not by reading the code.
- **The manual capture is not under the lock.** `capture_evidence` (the evidence button, not a session) predates C7 and still writes its image and row without `_store_lock`. This review does not change it, so the claim above is about the session writers and the prune only.
- **The page's ⟳ turns a part once per check.** A turn clears the check it used (`VCAL.lastPart`), so a second ⟳ measures the part again before it turns it. A check made with the factory figure is never turned. A record that is stored but not activated (a warn or a fail of the R test) stops ⟳ with `VCAL_R_NOT_ACTIVE_FA`, and no turn is sent. 💨 clears the last check and the last turn, because the part may be off the nozzle.
- **↔ repeats the turn's own angle.** It sends the `rotate_deg_actual` of the last turn with 0 R steps. The page sent 0 before, and the review's 20 deg case read that as 35 µm of centre residual.
- **The R note follows the steps field.** Block R's warn-note shows the steps and seven times them back (`vcalRNoteRender`); it had fixed figures.
- **Three refusals have their own text.** `pose_mismatch` with `why: r` says the R angle now and at the check, and that nothing turned. `r_cal_missing` with `why: turn` says the record is not active. `part_move_too_large` with `in_check` says the part was rejected and no correction is shown; without it, the text says no motion started.

**The residuals, for every move these make** (the same words as C7's):
- the E-stop is single-channel and needs a person: nothing stops this machine automatically except software that may itself have failed;
- no external device monitoring (EDM);
- no guard interlock;
- racking (Y1 against Y2) is undetected;
- no controller or drive enforces a travel limit: the soft limits live only in the PowerShell host, relative to this session's datum;
- the head and gantry boards acknowledge nothing, so every Z height and R angle is what was sent, and no software stop is proven to reach the head board's Z lifts (`106r`'s effect on a Z lift is unproven);
- a part held at focus − T is lowered by a belief about the nozzle's height, and a run that ends part-way leaves the nozzle down and R at its last angle sent.

**What this is not.** It is not a safety function and it moves nothing new. The new refusals stop a turn that would have followed a check that did not measure it; they do not stop a machine that is already moving. The rotation bound of 1700 steps binds only where |k_R| is above about 18.9 steps per degree (1700 ÷ 90). At the stub's −17.81, a 90 deg correction is 1603 steps, under it.

**Findings not taken.** The review's example of a 100 deg correction cannot occur at a symmetry of 180: the correction's rotation is taken in (−90, 90]. The rotation bound is kept as written; no test was changed to fit that example.

**Tests:**
- `scripts/test_vision_core.py`, 155 checks: under python3 3.13, and under Python 3.8 with OpenCV 4.8.1, both pass. The new check is `part_verify_params` refusing a part with no `r_steps_at_check`; the part_verify fixture now carries the field the check always sends.
- `scripts/test_camera_v2.py`, 253 checks, on OpenCV 4.10, on the FakeRig over HTTP. The C7 review probes: a reject's answer with no correction keys while its evidence row keeps them; a 0.45 mm correction refused `part_move_too_large` in the check, and a 0.35 mm one that passes into part_verify; `_verify_move_check`'s cases; `part_verify` refusing 1755 R steps; a turn refused `pose_mismatch` (`why: r`) after R moved 5000 steps, and a 0-step verify accepted at that angle; a turn refused `r_cal_missing` (`why: turn`) with `k_r_assumed` true or a foreign `r_cal_id`; a part check and a plate both writing their crops under `_store_lock`, and a prune that waits while a writer holds it. The calibration probe that checks the lock runs a plain plate: it had a mid-run knock, which ends the run before any frame is stored.
- `scripts/test_evidence_archive.py`, 18 checks, under OpenCV 4.10 and under Python 3.8 with OpenCV 4.8.1.
- `scripts/test_vcal_page.mjs`, 353 checks, under node against stubs. New: ⟳ twice measures the part again before the second turn; an R test that says warn or fail (stored, not active) stops ⟳ with its text and sends no turn; a factory-figure check is not turned, with or without a verified R; 💨 then ⟳ measures again; ↔ after a 20 deg turn sends 20 deg and 0 R steps; the R note at 500 steps reads 500 and 3500, and a dash for an unreadable field; the three refusal texts and their figures. The ↔ check from C7 now expects the turn's own angle (4 deg in its stub). That expectation encoded the old behaviour and is changed, not loosened.
- The full `scripts/run_ps_tests.ps1` under pwsh 7: 16 suites, 16 passed, 0 failed (the page suites included).

**Not verified.** Nothing ran in a browser or on the machine, and the page was not clicked through. The part figures come from the FakeRig and from stubs. The 1600-step fallback is unmeasured. Windows PowerShell 5.1 was not run; pwsh 7 was. The pwsh run started before the last edit to `vision_session.py` (the bounds detail above); the PowerShell and page suites do not load that file, and the Python suites were re-run after it. The optional mutation checks were not run.

## 2026-10-21 (0201 plan, commit C8) — the calibration history lists the 500 newest records; it can roll one back or write an older nozzle file again; the page stops calling unmeasured figures verified

**What changed.** The plan said no entry was needed for C8. One is written, because a rollback and a nozzle-file write from an older record change what later moves do.
- **The history.** `#vcalHistDet` in the calibration card lists the stored records from `/api/v2/cal/history?limit=500`, newest first. 500 is the most one answer carries, so the page shows the 500 newest; an older record is not on the page, and the count says so when 500 come back. Each row has the time on the Persian calendar, the kind, the key figures, the verdict and the active record (●). It is read when it is opened, and again with each read of the active record while it is open. Every field of an answer is escaped. The load writes only its own status line (`#vcalHistStatus`); an action's result has its own line (`#vcalHistOut`), so a refresh cannot erase what an action said. A stale answer does not replace a newer one. A camera service that does not answer, or is older than `/api/v2`, is said so.
- **Rollback.** «فعال کن» on an ok or warn record that is not active asks one confirm; the text names what changes, and a warn record is named as boundary (⚠). It calls `/cal/activate` for that id; then, for top_plate and bottom_map, the preview scale of the now-active record is posted (`/api/topcam/cal`, `?cam=bottom`). The activation is written to the page's job log with its kind, its record id and, for a warn record, the boundary word. A fail record has no button, and `vcalActivate` refuses one without sending anything. A call with no level, or with a level other than ok or warn, is refused too: the page has no default. The camera service refuses a fail record as well (409, `fit_residual`), and any level other than ok or warn.
- **Writing an older nozzle file again.** «↩ دوباره ثبت در فایل نازل‌ها» on an ok or warn `nozzle_axes` record calls `vcalAxesAccept`: one confirm (for a warn record it says the result is boundary); an activation if the record is not active, which is logged; then the record's own proposal to `/api/calibration/apply-offsets`, whose success `vcalApplyOffsets` logs as before. Block 3's «ثبت آفست‌ها در فایل نازل‌ها» takes the same path. Only a verdict of ok or warn writes offsets: the page refuses a fail record, a record with no verdict and a record with any other level before the confirm, and nothing is sent. Before this commit the page checked only for fail; the camera service's refusal to activate was the other guard.
  - If the record is activated here and the write is then refused, the record stays active and the nozzle file is unchanged. The page says so on the line after the refusal.
  - Activating a `nozzle_axes` record by «فعال کن» does not change the nozzle file. Only «↩» does.
  - A nozzle whose focus depth is written is lowered to that depth by a later «رفتن روی دوربین پایین», without its height being measured. The confirm says so. The new offsets change where later moves go.
- **data-motion on four routines** that start a routine of this page: `wizImprint()`, `wizBottomCal()`, `autoCenterAi()` (AI Center), and the matrix's «کالیبره», which runs `selectNozzleForCalib` and so `moveToBottomCam()`. None carried the marker before.
- **Refusals.** `vcalChangeRefusal` is checked before activation, before the bridge click and before the offsets write. While the runner (`autoRunning`, `stepBusy`, `handStep`) runs, while a plan of this page runs (`VCAL.busy`), or while a routine of this page is registered in `PAGE_MOTION`, each action is refused with a line and nothing is sent. The bridge click had its busy and routine checks before; the runner check is new to it, and its refusal says that the bridge was not given.
- **Honesty labels.** The reticle says 1.6× magnification (640 ÷ 400, the crop size) and an assumed 3.75 µm/px; it said 2.5× and «زوم دیجیتال». The nozzle-centre badge says «مقیاس فرضی ۳٫۷۵» on both its labels and no longer says «تایید شده (< 15µm)»; its under-15 label is neutral rather than green, and its figure is written in Persian digits. The matrix's tip column reads «نامعلوم» where it had a fallback tip name that the server does not send (`Micro Tip`); a tip type the server does send is shown as sent. The matrix's letter, wobble phase, focus depth and last-cal date are escaped.
- **Comments.** Each block that this change adds or edits, and that moves the machine or changes what a move uses, restates the standing residuals: the activation, bridge and offsets paths, the history's render, load and actions, the two confirm texts, and AI Center.
- **`docs/camera-integration.md`.** The `.tup` scales are 16.1 µm/px for Mark (proper rotation), 29.2 µm/px for xz (proper rotation) and 36.3 µm/px for xz0 (mirrored, det < 0). The doc had xz and xz0 together at ≈ 0.036 mm/px. Mark's and xz0's figures are computed from the matrix entries that the tests in `smt-migration/src/tup.rs` assert; xz's is the plan's figure, since `xz.tup` is not in this repository. The doc now describes the history as the 500 newest records, and the journal as having no event for an activation.
- **`camera_service.py`.** A comment only: the crop is a 1.6× magnification (640 ÷ 400), not 2.5×.

**Residuals, as built.** These hold for every move the activations and writes above are used by, and for the figures the badge and AI Center use:
- the E-stop is single-channel and needs a person: nothing stops this machine automatically except software that may itself have failed;
- no external device monitoring (EDM);
- no guard interlock;
- racking (Y1 against Y2) is undetected;
- no controller and no drive enforces a travel limit: the soft limits live only in the PowerShell host, relative to this session's datum;
- the head and gantry boards acknowledge nothing, so every Z height and R angle is what was sent; no software stop is proven to reach the head board's Z lifts (`106r`'s effect on a Z lift is unproven);
- a nozzle lowered by a written focus depth is lowered by a belief about its height;
- the µm figures are at 3.75 µm/px, which this machine has not measured. The badge's figures are the same whichever bottom map is active. AI Center jogs the gantry by the same offset, so that move is at the assumed scale. The move was already there before C8; C8 adds its data-motion marker and its comment, and changes no number;
- a «↩» whose write is refused after its own activation leaves the record active while the nozzle file is unchanged (above). Activation is recorded in the page's job log only: no journal event records it, so a rollback is not in the journal.

**What this is not.** No new routine moves the machine. The refusals stop an action that would change a scale or a nozzle file while a move is under way from this page. They do not see another window of this page, the server's own routines, or a machine that is already moving, and they are not a safety function. From the moment of activation, a rollback changes the scale that `centerOnMark`, recover-from-mark and the older wizards move by, and the R scale that ⟳ turns by; «↩» changes the offsets that «رفتن روی دوربین پایین» uses. Each is an operator's click behind a confirm. Neither is a safety function.

**Deviations from the plan.** (1) The plan's badge rule, "unless a bottom_map is active", would have claimed a measurement, because the service computes the figure at 3.75 µm/px whatever map is active. The label always names the assumed scale. (2) The reticle rings are still computed at 3.75 µm/px; the reticle's text says so. (3) The matrix's fallback tip name is replaced by «نامعلوم», which the plan did not list. (4) The history's «فعال کن» and «↩» carry no data-motion, following the C6 convention for buttons that only change a record. They are gated by the refusals above and by the confirm. (5) A record whose verdict is not ok or warn is refused on the page for «فعال کن» and «↩», not only by the camera service; «↩» had no verdict check before this commit. (6) The 29.2 µm/px for xz is the plan's figure, not one read from a file in this repository. (7) The plan said every stored record is listed; the page lists the 500 newest, the most one answer carries. (8) The plan named no journal event for an activation; none was added. That is an owner decision. (9) The plan said no entry was needed for C8 (see the first line).

**Tests:**
- `scripts/test_vcal_page.mjs`: 432 checks, all pass under node against stubs (353 before C8, 79 added). They cover the text and markup (the four markers, the history card and its one button, the labels, the docs, the comments of the blocks listed above, this entry), the Persian date in each row and its fallback, the history's escaping and buttons per row, the load and its stale-answer guard, the refresh only while open, each activation and its confirm, the job-log line, the refusal of each action under each kind of running work, «↩» with an inactive, an active, a fail, an empty and an unknown-level record, the partial state, the race between a slow history answer and each action's result line, and boot (the badge's labels, the matrix's cells, the history read at boot).
- The test's DOM stub now gives `innerHTML` and `textContent` one shared content, as a DOM does. Before, they were separate fields, so a write through one never replaced the other and an overwrite could not be seen. The boot stub is the same.
- Thirteen deliberate breaks, each made in a scratch copy and not in the repository, were each caught by at least one new check: the history status written to the action line; the offsets allowlist removed; a default level of warn; the activation not logged; the AI Center comment's scale statement removed; the history read at 50 rows; the matrix letter unescaped; the under-15 badge green again; the bridge click given the activation context; the partial-state line removed; the boundary line removed from the offsets confirm; the history date column raw; a block button without its level.
- `scripts/test_page_stop.mjs`: 53 checks, all pass.
- Python, under the shared lock, each run exit 0 with no FAIL line. `python3` 3.13.16 with OpenCV 5.0.0: `test_vision_core` (155 checks), `test_camera_v2` (253), `test_evidence_archive` (18), `test_journal_service` (166), `test_journal_store` (263). The same 3.13.16 in the `cv4env` venv with OpenCV 4.10.0: `test_vision_core` (155), `test_camera_v2` (253), `test_evidence_archive` (18). Python 3.8.20: `test_evidence_archive` (18). `test_vision_core` and `test_camera_v2` did not run under 3.8, because `import cv2` fails there and no OpenCV build for that interpreter is available in this environment. That is a gap in what was run, not a pass.
- The full `scripts/run_ps_tests.ps1` under pwsh 7.4.6, run under a shared lock with the other worktrees: 16 of 16 test files passed, 0 failed, 0 not run (the suite runs `scripts/test_vcal_page.mjs` and `scripts/test_page_stop.mjs` too). Windows PowerShell 5.1 was not run.

**Not verified.** Nothing ran in a browser or on the machine, and the page was not clicked through: the race and the partial state were checked against node stubs of the camera service and the server. The Persian calendar text was checked under node's ICU only. `xz.tup` is not in this repository. The 3.75 µm/px is not measured on this machine. The history shows at most 500 rows. No journal event records an activation.
