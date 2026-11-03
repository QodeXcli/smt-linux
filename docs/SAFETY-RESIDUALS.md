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
- With the Y2 ratio not verified, `Enable-Drives` does not run, the vendor program keeps running, and an armed machine is stopped at the next sync with the restart text. That text then reads as a controller reboot when it may not be. This machine's configuration has the ratio verified, so the case is not expected, but it is untested. The ARM reply in that case reads `Arm did not take. SAFE STATE: ZMC program restarted (controller reboot?)`, which is not what happened. Asked of the owner on a decision card on 2026-10-20: send `STOPTASK 0` on every connected arm, keep this, or limit the armed term to a verified ratio. **Answered 2026-10-21: the owner says the Y1 and Y2 conversion ratios are identical and that he checked it (his check, on the quantity he named, not a measurement by this project). That takes away the premise of the question, an unverified Y2 ratio, and the behaviour is unchanged.** `gantry.y2_direction_verified` in `machine-state.json` (the follow ratio and its sign, a separate figure that this answer does not name) is still what gates `Enable-Drives`, and the case returns if the flag is ever false.
- The restart check runs when the server syncs: at start, on each `/api/status` poll (the page polls about once a second while it is open), and inside request handlers. It does not run during the busy waits (park, bottom camera, homing), which answer `/api/status` without a sync, so a restart that starts during one of those waits is seen only after it. This is the same for the datum case; the armed case inherits it.
- Only task 0 is watched, and only for `Task:0 Running`. A program started in another task, from RTSys, or from an autorun outside this server is not seen by this check.
- `Enable-Drives` does not read the reply to `STOPTASK 0`. A STOPTASK that did not take would show as the restart text on the arm's own sync. The ZMC error is journaled by `Write-JournalZmcError`, not acted on.

**What this is not.** It is not a new safety function. The restart branch sends `RAPIDSTOP(2)` and `WDOG=0` to the ZMC while it is still marked connected. Whether they halt a move the ZMC was already running has not been measured, so such a move may go on until it ends or until the E-stop. Single-channel E-stop, no EDM, no guard interlock, no enforced travel limit, racking undetected, the vendor boards' silence, and the effect of 106r on a Z lift are all unchanged.

**Tests.** `scripts/test_stop_core.ps1` has seven cases for this change, with the drives on or off, the datum set or not, and the flag true or false. An armed machine with no datum and the program running stops with cause `zmc_restarted`, is disarmed, and records one `zmc.program_restarted` after its `safe_state`; the same with the gantry off. A datum-only case, disarmed with the gantry off, stops nothing and records one row with `safe_state` false. A second sync with the program still running and the machine disarmed sends and records nothing. With the flag false, armed with no datum, two syncs send and record nothing and the machine stays armed. Disarmed with no datum and the program running, as at every boot, two syncs send and record nothing. The simulator now models `STOPTASK 0` as stopping task 0. One case runs an arm (`Invoke-Arm`, then a sync) with the Y2 ratio verified and the vendor program running: `STOPTASK 0` is sent once, the arm takes, and nothing trips. Removing that `STOPTASK 0` from `Enable-Drives` makes this case fail. The armed-with-no-datum case fails against the pre-change `webui-server.ps1`. The existing restart cases use the datum and are unchanged, as are those in `scripts/test_event_log.ps1`. The full runner (`scripts/run_ps_tests.ps1`) passed under pwsh 7.4.6 in the working sandbox: 14 passed, 0 failed, both before and after the review fixes. Not run under Windows PowerShell 5.1; CI's ps-tests job runs the same runner. Not tested: an arm with the Y2 ratio unverified (the owner's 2026-10-21 answer says the ratio is checked, and the case stays untested).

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

## 2026-10-20 (step 8, correction) — the boards' reports are taken on a thread of their own, and Reset and the head reset refuse before anything moves while UDP 6666 is not heard

The first version of production-cycle plan step 8 (commit `7e377e2`, the entry above) is corrected by the
commit that adds this entry. That commit is not rewritten, and the entry above is kept exactly as it was
published: this entry, the commit body and the code carry the change. What the entry above says and no
longer holds is quoted word for word under *Superseded* at the end of this one. The correction was itself
reviewed before it was committed, and the faults that review found are fixed here too (marked *review*).

### What was wrong in the first version
- ⚠ **Reset swept the gantry after a head reset that could not hear the boards.** While UDP 6666 was held by
  another program, the head reset refused before `101w`, as intended, but the Reset homing cycle then went on
  to sweep the gantry across the work area with no `101w` sent, so no nozzle was raised by that reset. Only a
  nozzle this server itself had sent down stopped the sweep (`Get-NozzleTravelProblem`). A server running
  `7e377e2` still behaves so.
- **A `p` from the gantry board completed a head reset**, and a `P` left over from an earlier reset could too:
  the head reset drained up to 200 waiting reports and then took `P` or `p` from any sender.
- **Reports were taken off the socket only by the main thread**, so during the busy waits (homing, park, the
  bottom-camera move, purge) they waited in the OS buffer, which drops a burst larger than itself unseen.

### What changed
- **The listener.** The server listens on UDP 6666 from start-up, in a runspace of its own
  (`$boardRxWorker`), started by top-level statements like the feeder worker and stopped at shutdown. It binds
  once with `ExclusiveAddressUse` and no address reuse, a 50 ms receive timeout and a 1 MB receive buffer, and
  while the bind fails it tries again every second. It takes every datagram as it arrives, whatever the main
  thread is doing, and keeps each as `{seq, mono_ms, utc, ip, port, text}`. The board is decided by source
  address only: `$HeadIp` is the head, `$GantryIp` the gantry, anything else is foreign (counted, never used).
  Each text is decoded by `ConvertFrom-BoardReport`, a pure function. The gantry's position stream and both
  boards' heartbeats are counted and never queued; every other report goes into its board's own queue, 4096
  deep, oldest dropped first and counted. The listener sends nothing.
- **The main thread takes the reports in, a bounded batch at a time** (*review*). `Update-BoardReports`, from
  `Invoke-MachineTick` at every pass of the main loop, and `Read-HeadReport`, in the head reset's wait, each
  take at most 256 reports (`$boardRxTakeMax`), oldest first by seq across both boards, and leave the rest
  queued. The correction as first written took both queues whole: 2 x 4096 reports cost the request thread
  0.9 s in the review's run, and while it works nothing serves a STOP (the main loop takes waiting requests only
  between passes, and the head reset checks for a STOP only between two reads). Now one take costs a STOP at
  most one batch, and the head reset, finding nothing new while reports are still queued, takes the next batch
  at once instead of sleeping, after its STOP check.
- **The status and the journal.** `Update-BoardReports` fills `$machineState.boards` for `/api/status` and
  records `board.report` and `board.motion_token`, at most one per sender and kind every 10 s. The listener
  gaining or losing the port is recorded at most once a second, and (*review*) a change that meets that gate is
  kept and written when it opens: the correction as first written dropped it, so a bind that followed a failure
  within a second (the listener retries every second, so the usual case) left "not bound" as the journal's last
  word on a bound port.
- **What arrived after a `101w` can be read off the PC** (*review*: the documents said so before the code did).
  The head reset's result and its `head.reset` row carry `reset_token` (`P`, `p`, or `""`: which ended it),
  `heard` (every report from the head's address it read, in order, 64 kept) and `since_seq`.
  `GET /api/board-reports` carries `recent.head` and `recent.gantry`, each board's newest 64 reports with
  `seq`, `mono_ms`, `utc`, `ip`, `port`, `kind` and `text`, oldest first.
- **The Z log** (`GET /api/head/z-log`): each Z frame `Move-NozzleZ` handed to the network, the head reset's `101w`
  when it was, and (*review*) each stop's `106r` that was, each stamped with a time and a datagram number read
  just **before** its frame is sent (`Get-ZLogStamp`; *review 2*, see the 2026-10-20 entry at the end of this file),
  and a stop's `106r` written after the stop's last board frame so that it delays none of them. A frame that was not
  handed to the network is not logged. The head's `z,<pulses>,s` and `D` reports are paired with the newest command
  whose stamp is earlier than each one's **arrival**, by the listener's time stamp, so a report taken in later is
  still paired by when it came, and a lift's report after a STOP is paired with the `106r`. Nothing is decided from it.
  (*review 1* stamped each command after its send. A report the frame caused could then sort before its own command,
  and that is what *review 2* closes.)

### A safety-relevant change: Reset and the homing route refuse before anything moves while 6666 is not heard
- `/api/datum/reset` refuses before the arm (nothing is enabled, nothing moves) with `Reset stopped before
  anything moved, and the nozzles were not raised: …` and code `board_reports_unbound`.
- `/api/datum/home` refuses before the datum is cleared, with the same text and code.
- If the listener loses the port between that check and the head reset, the head reset refuses before any
  frame, and the homing route then refuses too, with no sweep. The datum has been cleared by then, and the text
  says so; nothing has moved, and a completed Reset sets it again.
- (*review*) **When Reset armed the machine in the same request** and only then found the port lost (at the
  homing route's check or at the head reset's), the drives are enabled by then: the refusal says `Reset armed
  the machine, then stopped before anything moved, …` and that the machine stays armed with the gantry drives
  enabled, with code `board_reports_unbound_armed`, where the correction as first written said, in English and
  in Persian, that nothing had been sent. The machine is left armed, as after any other Reset that stops after
  its arm; the operator disarms it.
- (*review*) `/api/head/z-home` answers code `head_reset_unbound`, whose Persian names the head reset's own
  button (`⌂ ریست هد`), where it named Reset's.
- (*review*) A listener that holds the port and has stopped looping (`stalled`) refuses the same way, and its
  refusal says the port is bound but not read, not that it is not bound.

⚠ This removes one way to sweep the gantry with the nozzles where they were. It is not a safety function: it
depends on this server's software running correctly, and it does not change what stops the machine.

### What replaces the first version's main-thread residual
The first version took the reports off the socket only from the main thread, so during the busy waits a burst
larger than the OS buffer was dropped by the OS unseen. The listener's own thread now takes them off the socket
continuously. What remains:
- ⚠ **A burst larger than the 1 MB receive buffer, arriving while the listener's thread is not running** (the PC
  starved of CPU, or the runspace stuck), is still dropped by the operating system, and this server cannot see it.
  A listener that has not looped for 2 s is reported (`problem_code` `stalled`) and refuses the head reset and Reset.
- ⚠ **Each board's queue holds 4096 reports.** Past that the oldest is dropped and counted per board (`dropped`, in
  the status and on the page). Nothing acts on the count. One board's flood cannot evict the other's reports.
- ⚠ **A STOP waits for the batch being taken in.** One take is at most 256 reports. In one run of
  `scripts/test_board_reports.ps1` under pwsh 7 on the build machine, the first take of a full 2 x 4096 backlog
  took 15 ms and the slowest of its 32 takes 74 ms. Windows PowerShell 5.1 x86 on the machine PC is expected to
  be slower and has not been measured.

### Residuals, as built
- ⚠ **Port 6666 is one socket.** While the vendor's own software (or any other program) holds it, this server
  hears no report: the head reset, `/api/head/z-home`, Reset and the homing route refuse before any frame and
  before anything moves (except Reset's own arm, above, when the port is lost after it), the page shows a red
  banner, and the journal records `listener_unbound`. The server takes the port within about a second of it
  being freed.
- ⚠ **Attribution is by source address, and nothing authenticates it.** A device on a board's subnet that sends
  from that board's address is taken for that board. A foreign sender is counted and recorded, never used.
- ⚠ **A report is what a board said.** The boards acknowledge nothing. `P` does not prove a move, a `z<n>` does not
  prove a lift is at its home sensor beyond what the board sent, and `z,<pulses>,s` names no nozzle, so the Z log's
  pairing is a guess whenever two Z commands are close together. Nothing is decided from the Z log.
- ⚠ **Which token answers `101w` is not established** (`docs/udp-protocol.md` §10.39). The server accepts `P` or `p`
  from the head as the end of the reset because the plan names both. Which board sends the small `p` is not yet
  measured on the machine; `reset_token`, `heard` and `recent` are there to measure it.
- **`KK`, `by` and `bc` are recorded and never acted on.** The vendor's software starts a placement cycle on `KK`
  and widens the rails on `by`; this server does neither, so a board's request does nothing here.
- **The journal's records are rate-limited**: one per sender and kind every 10 s, the rest counted in the next
  record's `suppressed`; the listener's own changes one a second, postponed and never dropped, and a port that
  flaps faster shows as `bind_tries`. The status counts everything.
- ⚠ **A head reset whose `101w` did not leave this PC still waits its timeout** (30 s here, as before), and then
  refuses (*review 3*). The wait is kept, because the homing route's sweep and a STOP's wait follow from its length.
  The refusal comes after the wait, whatever the head is heard to say in it, and the reset writes no lift state
  (*review 3*). The homing route then goes on to its gantry sweep, as it does after any head reset that did not run
  or did not report, unless the nozzle-travel check finds a nozzle this server sent down. The code at the homing
  route says that is deliberate ("as before"). It is recorded here because the sweep does not wait for the head to
  say it homed, and this entry does not change it.
- This is not a safety function. The stop path is changed in one way only (*review 2*): a stop's `106r` to the head
  board is stamped with two reads made just before that frame is sent, and written to the Z log after the stop's
  last board frame, which delays no frame; a 106r that did not leave is not logged. The E-stop is still
  single-channel and needs a person. There is no external device monitoring (EDM), no guard
  interlock, and no travel limit enforced by a controller or drive. Racking (Y1 against Y2) is undetected. The
  vendor boards acknowledge nothing. The effect of `106r` on a Z lift is unproven, so no software stop is known to
  reach the head board's Z lifts or rotations.

### Not yet seen on the machine
hamed runs one head reset on the machine, with a hand on the E-stop, after this lands and before anything else:
the vendor's software closed first, so 6666 is free; then the head reset's result (and its `head.reset` row:
`reset_token`, `heard`), `GET /api/board-reports` (`recent.head`, `recent.gantry`) and `GET /api/head/z-log` (the
`101w` and its `seq`) show what arrived after `101w`, in what order, and from which address. The on-machine check
is listed in `/mnt/project-files/production-cycle/plan-fa.md`. Nothing in this entry has run on the machine, and
none of it has run under Windows PowerShell 5.1.

### Tests
`scripts/test_board_reports.ps1` (rewritten to the plan's list, 107 checks, with the real functions, the real
worker and the real start and stop statements, on loopback with senders bound to 127.0.0.2, 127.0.0.3 and
127.0.0.9): a parser table for every inbound word in `docs/commands.md`; the bind with no address reuse;
attribution; the stream and the heartbeats never queued; the real `Invoke-HeadInit` homing 8 nozzles from `z1`…`z8`
and `P` fired from the head's address, with its `reset_token`, `heard` and `head.reset` row; a `p` from the gantry's
address not completing it; `KK`, `by` and `bc` causing zero outbound frames; a 3000-datagram flood dropping 2000 at a
cap of 1000 without evicting the head's five reports, and at the real cap of 4096 a 3000-report push queued with none
dropped and a second one dropping 1904 (*review 2*); a bind conflict giving `bound=false`, `port_held`, the head
reset refused before any frame, `/api/head/z-home` answering `head_reset_unbound`, and the port taken once freed,
with its `listener_bound` row written although the bind came inside the one-second gate after the failure's row
(22 ms after it in one run; *review*); the status, the journal rows and their rate limit; the Z log, with a report still queued when a second
Z command went out paired with the first by its arrival time (*review*), a stop's `106r` logged once, stamped before
three slowed gantry frames and written after them, and a report after it paired with it (*review*);
`recent.head` and `recent.gantry` (*review*); no listener at all, and a stalled one, whose refusal says the port is
bound but not read (*review*); with both queues full, one take of 256, oldest first across both boards, the whole
backlog in 32 takes in order, a STOP during a head reset served after one take, and a head reset whose replies
arrive behind 4096 of the gantry's reports still completing (*review*); the server's shutdown freeing the port.
Ten mutants of the server were run against it and each failed it: pairing by drain order, a time stamp taken at the
drain, an unbounded take, the listener's state moved on an unwritten row, the `106r` stamped after the gantry
frames, no `106r` entry, no `reset_token`, the stalled wording, no `recent`, and no `head_reset_unbound`.
In review 2 the Z log's stamps and the unsent `101w` gained checks (16), (17a) to (19): a report the Z move causes,
taken in before `Move-NozzleZ` returns, pairs with that move (17a); a report the `101w` causes pairs with it (17b); a
`101w` this PC could not send is not logged, the reset is not ok and says why, and it waits its time, even when the
head's own `z1`…`z8` and `P` are heard in that wait (17c); a head report the stop's `106r` causes pairs with the `106r`
(18); and each stamp is read before its frame and each record written after it (19). Four mutants were then written as
copies of the server, kept outside the repository, and each failed at the intended check: the `Move-NozzleZ` stamp read
after the send (fails 17a twice and 19); the `101w` logged though it did not leave (fails 17c's first check, with
`logged=1`, and its second, because the mutant's `else`, which gives the reason, is then never reached); the `106r`
stamp read after the send (fails 18 and 19); and an unsent reset able to come out ok (fails 17c's second check only,
since the timeout path already returns not ok when nothing is heard).
`scripts/test_homing_sim.ps1` has six step-8 cases: Reset refused before anything moves; refused before the arm
while disarmed; the port lost between the route's check and the head reset (no sweep, the datum cleared and
said so); and (*review*) the port lost after Reset's own arm, at the homing route's check and at the head reset's
(refused as armed, `board_reports_unbound_armed`, the machine left armed, nothing moved), and on an already armed
machine (not reported as armed by Reset). `scripts/test_page_board_reports.mjs` checks that every code the server
can answer with has its Persian, the banner's sentence, `esc()` on hostile text, the refusal's code reaching the
toast, and (*review*) the armed and head-reset Persian, their text fallbacks, and the card's EDM term.
`scripts/test_journal_store.py` checks the new kinds, the cause and its rule (with the armed and stalled texts),
and a reclassification from version 5 (to version 7 after review 2, when the head reset's "NOT done" text joined
`head_link`). Not run under Windows PowerShell 5.1. Not tested against a real board.

### Deviations from the plan
Where the built step differs from the plan for step 8, and why:
- **One queue per board, not one.** The plan has a single queue of 4096. The head's and the gantry's reports are queued
  separately, each 4096 deep, so one board's flood cannot evict the other's reports. Each board's drops are counted on
  its own.
- **The bind is retried.** The plan binds once at start. While the port is held the listener tries again every second,
  so the port is taken within about a second of being freed and the server need not be restarted.
- **Every board's heartbeat is counted, not only the gantry's.** The plan names the gantry's `t`. Any board's `t` is
  counted and never queued.
- **The Z log stamps before the send, and logs two more kinds of command.** The plan records each Z move with its
  `mono_ms`. Here each record carries a stamp read before the frame is handed to the network (`Get-ZLogStamp`: the
  listener's clock and its last datagram's number). The head reset's `101w` and each stop's `106r` are logged as well,
  each only when it was handed to the network. The plan names neither. Nothing is decided from either.
- **Pairing is by arrival, not by the last command.** The plan pairs each `z,<pulses>,s` and `D` with the last Z command.
  Here each is paired with the newest command whose stamp is earlier than the report's arrival, by the listener's clock,
  so a report taken in later is still paired by when it came.
- **`bc` is a board report, not a motion token.** The plan names `board.motion_token` for `KK` and `by` and
  `board.report` for the other non-stream kinds. `bc` is one of the latter, and is recorded as such and never acted on.
- **A take is bounded.** The plan does not limit how much of the queue one read takes. Here one take is at most 256
  reports, oldest first across both boards, so a STOP waits for at most one batch.
- **The flood test also runs at the real cap.** The plan's flood check counts drops at the cap. The test runs the flood
  at a cap of 1000, where 2000 drops are visible, and checks the real cap of 4096 separately (16).
- **A parameter frame that did not leave is named, not refused.** The reset sends the vendor's eight parameter frames
  and eight nozzle-output frames before its `101w`, as it always did. A frame that did not leave this PC is now named
  in the reset's message (`Frames of the parameter set that did NOT leave this PC: …`), and the reset still runs and
  can come out ok. The plan does not say this. Refusing a reset whose parameters did not all leave, before its `101w`,
  is a behaviour decision for hamed. It is not taken here (*review 3*, and the entry below).

### Superseded
The entry above said the following, which no longer holds:
- "The UDP listener on port 6666 (`Start-ReportListener`) now opens when the server starts, not on the first head
  reset. Each datagram is drained into a bounded queue (500 entries) at every pass of the main loop
  (`Invoke-MachineTick`) and whenever a reader asks (`Read-HeadReport`)." `Start-ReportListener` is gone; the
  listener is the runspace above, the queues are one per board, 4096 deep, and the main thread takes them in 256 at
  a time.
- "any other source is `other`." It is `foreign` now.
- "A head reset (`Invoke-HeadInit`) tries to open the listener first, and refuses at once, before any frame is
  sent, while the port is held." It no longer opens anything: it refuses at once, before any frame, while the
  listener does not hold the port or has stopped reading it.
- "Port 6666 is one socket. While the vendor's own software holds it, the listener cannot open and a head reset
  refuses, naming the port. Nothing else changes." `/api/head/z-home`, Reset and the homing route now refuse too,
  before anything moves (above).
- "Reports are drained at each pass of the main loop and by the head reset's own wait. They are not drained during
  the other busy waits (homing, park, the bottom-camera move, purge). A burst larger than the OS buffer during such a
  wait is dropped by the OS, and this server cannot see it." Replaced by the listener's own thread; what remains is
  stated above.
- "The head reset discards reports queued before it, as before." It no longer discards them: it counts only what
  arrives after its start, and the earlier reports stay in the status, the journal and the head's record.
- "`scripts/test_board_reports.ps1` has 14 checks: classification; open, a held port and reopen; a held-port head
  reset refuses before any frame; in-order delivery; gantry and other sources kept apart; a cap of 5 with 12
  datagrams drops the 7 oldest and keeps the newest 5; nothing listening does not throw; the status.
  `scripts/test_homing_sim.ps1` stubs the listener so the simulation does not bind 6666." Replaced by the tests
  above.

## 2026-10-20 (step 8, review 3) — the Z log's stamps are read before each frame; a 101w that did not leave this PC is refused and writes no lift state; an unsent Z move is still answered as sent (open for hamed)

**What changed.**
- `Get-ZLogStamp` reads two numbers, the listener's clock and the number of its last datagram, and sends nothing. It is
  read just before the frame is handed to the network, in each of the three places that log a command: `Move-NozzleZ`
  (each Z frame), `Invoke-HeadInit` (the head reset's `101w`) and `Send-StopBoardFrames` (the head's `106r`). The record
  keeps that stamp. Read after the send, as the correction above had it, a report the frame caused could be numbered
  before its own command and sort ahead of it.
- A command is logged only when it was handed to the network. The `101w` was logged before this whether or not it left;
  now it is logged only when it did. The stop's `106r` is logged only when it did, as the correction above also says.
- **Not changed, and open for hamed: a Z move whose frame did not leave this PC is still answered as sent, and its
  height is still recorded.** That is the behaviour at HEAD `23e5263`, and `scripts/test_event_log.ps1` (Move-NozzleZ,
  "a frame not sent") locks it. The Z log records no such move, since its frame did not leave. The comment above the
  send in `Move-NozzleZ` says a height the board never received is not recorded: that holds for the check before the
  send, and not for a failure in the send itself. The comment now says so, with a ⚠. See *Decisions for hamed* below.
- **A head reset whose `101w` did not leave this PC is not ok, and writes no lift state.** Its message is `Head reset
  NOT done. The reset command 101w did not leave this PC (<reason>), so the head board was not asked to reset. Nothing
  the head board reported in this wait is taken for that reset's answer.` It is given after the wait whether or not the
  board is heard to say anything in it, so one cause has one message. The timeout's own message (`The head board did
  not report its reset within 30 s …`) is for a `101w` that did leave. Before this, a reset in which `z1`…`z8` and `P`
  were heard came out ok and marked each lift it heard homed, at the top. Its result still shows what was heard, in
  `homed`, `reset_done` and `heard`, and carries `code` `head_reset_not_sent`.
- **A parameter frame that did not leave is named, not refused.** Each of the reset's eight parameter frames and eight
  nozzle-output frames is now checked. One that did not leave is named in the reset's message, and the reset still runs.
  Whether it should be refused is a behaviour decision for hamed (see *Deviations from the plan* in the correction above).
- The page shows the reset's refusal in Persian: `REFUSAL_CODE_FA.head_reset_not_sent` for the code, and a text rule
  for an answer without its code. The Z move's refusal uses the Persian that `Head board command not delivered` already
  has. Both are shown in the toast, which writes text and not HTML.
- That message is recorded under `head_link`, the cause a command the head board did not receive already has
  (`journal_store.py`, `CLASSIFIER_VERSION` 8). The phrase `The reset command 101w did not leave this PC` now matches
  wherever it stands in a message, and the Z move's refusal shares the existing prefix. A second message for the same
  cause had been classified `head_state`; the server no longer produces it, and the phrase rule keeps it `head_link` if
  it ever returns. Without the rule, `scripts/test_journal_store.py` finds an unclassified text and fails, which is
  what it is for.

**Why.** The review of the correction above found faults in the reset. A reset whose `101w` did not leave came out ok
and, when the head was heard, marked the lifts it heard homed. A reset that did not run must not look as if it ran, and
a refused command must not change the state that the travel check and the Z move read. The same review found the
unsent Z move (below), which is the same kind of fault in the Z move; it is left for hamed, because the fix changes an
answer that an existing test locks. The rest: the parameter frames' results were discarded; the page had no Persian for
the reset's refusal; one cause had two messages; and the tests did not check the lifts' state, so they passed on the
reset fault.

**What did not change, on purpose.**
- The head reset still waits as long as it did: up to 30 s, and it ends early only once the head's `P` (or `p`) is
  heard, and then when all eight nozzles have reported `z<n>` or three seconds have passed. The homing route's sweep, and how long a STOP can wait before it, follow from that wait. It is left alone and
  recorded as a residual below.
- A stop sends the same frames in the same order. Two in-process reads, which send nothing, come before the head's
  `106r`, and the Z-log record for it is written after the stop's last board frame.

### Residuals, as built
- ⚠ **The E-stop is single-channel and needs a person.** Nothing stops this machine automatically except software that
  may itself have failed.
- ⚠ **There is no external device monitoring (EDM), no guard interlock, and no travel limit enforced by a controller or
  a drive.**
- ⚠ **Racking (Y1 against Y2) is undetected.**
- ⚠ **The vendor boards acknowledge nothing.** `P` does not prove a move. `z,<pulses>,s` names no nozzle, so the Z log's
  pairing is a guess whenever two Z commands are close together. Nothing is decided from it.
- ⚠ **The effect of `106r` on a Z lift is unproven.** No software stop is known to reach the head board's Z lifts or
  rotations.
- ⚠ **A head reset whose `101w` did not leave still waits its timeout** (30 s here) and then refuses. The homing route
  then goes on to its gantry sweep, as it does after any head reset that did not run or did not report, unless the
  nozzle-travel check finds a nozzle this server sent down. Unchanged here: the timing is the homing route's.
- ⚠ **A parameter frame that did not leave does not stop the reset.** It is named in the reset's message, and nothing
  else. Whether the reset should be refused instead is open, for hamed.
- ⚠ **A Z move whose frame did not leave this PC is still answered as sent, and its height is still recorded.** So a
  lift the board was never sent for can read as moved, and an unsent up-move can let the travel check pass a gantry
  move while the nozzle is down. Pre-existing at HEAD `23e5263`. Open for hamed (see *Decisions for hamed* below).
- ⚠ **Port 6666 is one socket.** While another program holds it, the head reset, `/api/head/z-home`, Reset and the homing
  route refuse before anything moves.
- ⚠ **A STOP waits for the batch being taken in**, at most 256 reports.
- ⚠ **Nothing here has run on the machine or under Windows PowerShell 5.1.**

### Decisions for hamed (not taken here)
- **A Z move whose frame did not leave this PC.** Today the height is recorded and the call answers `""`. The fix is small:
  refuse with `Head board command not delivered: the Z frame did not leave this PC (…)` and record nothing. It changes the
  answer that `scripts/test_event_log.ps1` asserts for "a frame not sent", which locks the current behaviour, so the
  change needs your decision before that expectation moves. Until then it is a known, pre-existing gap, and the comment
  above the send in `Move-NozzleZ` says so with a ⚠.
- **A reset whose parameter frames did not all leave.** The reset still runs and can come out ok, with the frames named
  in its message. Whether it should be refused before its `101w` is your call.

### Tests
`scripts/test_board_reports.ps1` has 107 checks, and all pass under pwsh 7 on the build machine. This pass adds two checks
to (17c), which now also checks the lifts' state before and after both not-sent resets (four checks in all), and (17e),
which checks that a parameter frame that did not leave is named and the reset still runs. (19) gains a self-check that
`Find-Code` never matches a comment. Two mutants of the server were run as copies outside the repository, each with one
fix undone: the state write unguarded (fails both (17c) state checks) and the parameter note dropped (fails (17e)). Each
failed at the intended check, and the unmutated server passes. The earlier mutants are under *Tests* in the correction
above. Run on the build machine under pwsh 7, not under Windows PowerShell 5.1: `scripts/run_ps_tests.ps1` passes 16 of 16
(`test_board_reports.ps1` 107 checks, `test_homing_sim.ps1` 39, `test_stop_during_homing.ps1` 5, `test_page_board_reports.mjs` 44 checks and `test_page_stop.mjs`);
`scripts/test_journal_store.py` and `scripts/test_journal_service.py` pass on three interpreters. The Python classifier's
version is 8, from 6 at HEAD: the first pass of this step's review added the `head_link` rule (7), and review 3 added the
phrase's other position (8).

## 2026-10-20 (journal step 8) — the launcher records the window-close disarm, waits 500 ms before the kill, starts the journal service, and a failed start stops only what it started

**What changed.** `Launch-SMT-Studio.ps1`, the launcher behind the "SMT Studio" shortcut, now keeps a journal spool of its own (`<data root>\spool\launcher-<utc>-<boot>.jsonl`). When the app window closes it still posts `/api/arm?on=0` with the same 5 s timeout, and now records what came back as `launcher.session_end` `disarm_post`: `ok`, `timeout` or `error: <message>`. It then waits 500 ms, so the server's journal worker can write the disarm's own `safe_state`, before `Stop-Ours` kills the server, the camera service and the journal service. Before this change the kill followed the POST at once and its result was thrown away. The launcher also starts `journal_service.py` first, hidden, with no readiness gate; passes the data root to the server (`-DataRoot`) and to the service; and moves the previous session's logs to `logs\old` (the 30 newest per log kept) before anything starts. A start that fails (port busy, server exited, server silent for 40 s) is recorded with how it ended (`msg` `start failed: <how>`), and its spool is closed before its message box shows. When the server exits while starting, or does not answer within 40 s, the launcher now stops exactly the processes this launch started (`Stop-Started`: `Kill()` on the `Process` objects its own `Start-Process -PassThru` returned, each made to keep its process's handle right after its start, so a reused PID cannot be reached) and does it before the message box. Before this change a server that exited stopped nothing, and a silent server's start showed its message box and then ran `Stop-Ours`, which kills every server, camera and journal service whose command line names the code folder: if the operator started SMT Studio again while that box was up, dismissing it killed the second launch's server, possibly armed, with no disarm. The launcher sends nothing new to the machine: the window-close disarm POST, its URL, its timeout and the `Stop-Ours` kill after it are unchanged.

**Why it touches safety.** The window-close disarm is the only stop the launcher asks for, and the time between that stop and the kill is now 500 ms longer. A failed start now kills only what that start launched, and does it before its message box, so it can no longer kill a server that a later launch started while the box was up. Nothing else in the stop path changed: the server's `Enter-SafeState` sends what it sent before, in the same order.

**Residuals, as built.**
- ⚠ `disarm_post` = `ok` means the server took the request and answered it. It is not a confirmation that any drive switched off, that an axis stopped, or that a vendor board acted on its stop frame. Nothing acknowledges any of it.
- ⚠ A POST that times out (the server busy past 5 s) or fails (the server already gone) is followed by the kill all the same, as before. The gantry is then left as the ZMC was last told. The record now shows it (`launcher.session_end` becomes a warning), and the next session's `previous_session_armed` banner may recall it; both are a hint from the record, not a measurement, and neither stops anything.
- ⚠ Since production-cycle step 6 the homing, park, bottom-camera and purge waits serve a disarm as a stop and answer it, so the plan's case of a POST timing out in a 30 s park wait should no longer occur (not measured on the machine); a request the server is busy with for more than 5 s outside those waits still makes the POST time out.
- ⚠ Without Edge or Chrome the page opens in the default browser and nothing disarms the machine when that tab closes, as before this change. An armed machine stays armed, the ZMC's drive enable (`WDOG=1`) left on, until someone presses STOP or Disarm on a page, or the E-stop. The services stay up until the next launch's `Stop-Ours` kills them, without a disarm.
- ⚠ A server killed by a failed start (`Stop-Started`) gets no disarm. It never answered `/api/status`, so that launch opened no page on it, and the gantry is left as the ZMC was last told.
- ⚠ `Stop-Ours` still matches by command line at the start and at the window's close, as the plan says and as before this change. Starting SMT Studio while it is already running therefore still kills the running session's server, camera and journal service at the second launch's start, armed or not, with no disarm, and leaves the gantry as the ZMC was last told. It is recorded as `stopped_at_start`. Changing it is the owner's decision.
- ⚠ The 500 ms wait is a fixed wait for the record. It does not wait for the drives, the ZMC or a board.
- ⚠ A journal service that cannot start or cannot write costs the record only. The launch goes on and nothing is refused (the standing "only warns" default).
- ⚠ The launcher writes each of its own lines through to the disk before it goes on. A data folder that is slow to answer (an unreachable network share) therefore delays the launch, and at the window's close it delays the `Stop-Ours` kill that follows the disarm POST. It does not delay the disarm POST itself, which goes first.
- The journal, the launcher's spool included, is a record and not a safety function. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; no software stop reaches the head board's Z lifts or rotations, and the effect of 106r on a Z lift is unproven. The E-stop input is mapped to no controller, so pressing it cannot be recorded, and there is no E-stop event kind.

**Tests.** `scripts/test_launcher_journal.ps1` (99 checks) takes the launcher's real functions out of its source and runs them under PowerShell 7 on Linux. From the source it checks the order at the window's close: the disarm POST (5 s), `launcher.session_end` with `disarm_post` and `ps_pid`, 500 ms, `Stop-Ours`, `spool.close`, each once. It checks each failed start statement by statement: `launcher.session_end` with `msg` `start failed: <how>`, then `Stop-Started $started` (none for a busy port, and `Stop-Ours` never), then `spool.close`, then the message box, then the exit. It checks that `Stop-Ours` runs only for the leftovers and at the close, that each line is written through `FileStream(Append, WriteThrough)` and `Flush($true)`, that the logs rotate before the first start, and that the journal service starts first with no readiness gate. It checks that the comments over the journal, `Stop-Started`, `Stop-Ours`, the failed start, the close and the default-browser branch each carry every residual. `Stop-Started` is run against two sleepers whose command lines both name the folder and `journal_service.py`: it kills only the one it is given, also through an object looked up by id once `Open-ProcessHandle` has made it keep its handle. Against loopback listeners of its own, a 200 answer gives `ok`, a 500 gives `error: ...`, a listener that never answers gives `timeout` after about the time given, and a closed port gives `error: ...`. The exceptions Windows PowerShell 5.1 and PowerShell 7 raise for a timeout are classified from constructed instances. `scripts/test_journal_store.py` section 21 checks that the store keeps an `ok` disarm `info` and a `timeout` or `error` disarm a `warning`, and repeats the failed-start order and comment checks. Twenty-two mutations of the launcher are each caught, among them the failed starts stopping nothing, the failed starts back on `Stop-Ours`, the stop after the message box, `WriteThrough` and `Flush($true)` removed, a residual dropped from the default-browser comment, and the 500 ms wait removed. The full runner (`scripts/run_ps_tests.ps1`) passed. Against the launcher before this change, the new test fails 34 of its 38 source checks and stops. Not run under Windows PowerShell 5.1 and not run on the machine PC: the launcher's top level needs Windows, and the failed-start branches have never run. The manual smoke test is listed in `docs/JOURNAL.md` ("The launcher's smoke test on the machine PC"), and none of its steps moves an axis.

## 2026-10-20 (journal step 8, review) — a server that never starts ends the launch at once and is recorded, a browser that never opens is recorded, and the journal's stop pattern names the service's file

**What changed.** `Launch-SMT-Studio.ps1`, on the launcher's own paths, in three places. (1) A server whose `Start-Process` throws is no longer waited on. Its start sits in a `try` with `-ErrorAction Stop`, and a server that did not start is recorded as `launcher.session_end` `server_not_started` (`msg` `start failed: server_not_started`). Then the camera and journal services this launch started are stopped by `Stop-Started`, the spool is closed, and the message box shows, all at once. Before this, the null server read as one still starting, so the launcher waited the full 40 s, ran `Stop-Started`, and showed a box saying the server did not answer. The processes stopped are the same; the time is not. (2) A browser whose `Start-Process` throws is recorded as `launcher.session_end` `ended` `ui_not_started` (with `error`), in place of `window_closed`. The disarm POST and the `Stop-Ours` kill run as they did. Before this, the close went on the same way and recorded a window that had never opened. (3) `Stop-Ours` matches the journal service by `\journal_service.py`, not by the bare `journal_service.py`. A launch from this folder no longer stops a run of `scripts\test_journal_service.py`. The service the launcher starts, `"$root\journal_service.py"`, still matches; the server and camera service are matched as before.

**Why it touches safety.** Change (1) moves the stop of what a failed start launched from 40 s after the server fails to 0 s after. Change (3) narrows, by one file name, the set of processes a launch stops at its start and at the window's close. Change (2) changes the record only. The window-close disarm POST, its URL and its timeout are unchanged, and the launcher sends nothing new to the machine.

**Residuals, as built.**
- ⚠ A browser that does not start shows no box. The launcher posts the disarm and stops the services at once, and the operator is not told that the window did not open. That is what the launcher did before this change, and the record now says so (`ui_not_started`). Whether it should show a box, or keep the services up, is the owner's decision.
- ⚠ A server that never started gets no disarm. It never answered `/api/status`, so this launch opened no page on it, and the gantry is left as the ZMC was last told.
- ⚠ At the window's close the launcher's `launcher.session_end` is written before the 500 ms wait and the `Stop-Ours` kill, as the plan orders. A data folder that is slow to answer delays the kill by as long as that write takes, as the step-8 entry above records. This change does not alter that order; it is an open item for the owner (`docs/JOURNAL.md`, "Where the plan was silent (step 8)").
- ⚠ `Stop-Ours` still matches by command line at the start and at the window's close, as the plan says and as before. Starting SMT Studio while it is already running still kills the running session's server, camera service and journal service, armed or not, with no disarm, and the gantry is left as the ZMC was last told. Unchanged; changing it is the owner's decision.
- The journal, the launcher's spool included, is a record and not a safety function: it stops nothing, prevents nothing and detects nothing in time. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing; no software stop reaches the head board's Z lifts or rotations, and the effect of 106r on a Z lift is unproven. The E-stop input is mapped to no controller, so pressing it cannot be recorded, and there is no E-stop event kind.

**Tests.** `scripts/test_launcher_journal.ps1` runs 107 checks (99 before), under PowerShell 7 on Linux, against the launcher's own functions and its source. The new checks are: the server's start is in a `try` with `-ErrorAction Stop`, and `Open-ProcessHandle` follows it inside that `try`; the `server_not_started` branch comes after `$started` and before the stopwatch and the wait, and is a failed start (its record, `Stop-Started $started`, `spool.close`, the box, the exit); the browser's start is in a `try` with `-ErrorAction Stop`, its wait is guarded, and `ui_not_started` is written after the disarm POST and before the kill; `Stop-Ours` matches `*\journal_service.py*` and matches the launcher's own command line but not a run of `test_journal_service.py`; and `Stop-Started` kills through `$p.Kill()` and by no process id. The exit count goes from 3 to 4 for the new branch, and the failed-start pairs take it in; no existing check was removed. Four mutants of the launcher were each caught by the check written for them: `Stop-Process` in place of `$p.Kill()`, the bare `journal_service.py` pattern, the `server_not_started` branch disabled, and the `window_closed` guard removed. Not run under Windows PowerShell 5.1 and not run on the machine PC: the failed-start branches and the browser branch have not run there.

## 2026-10-20 (journal step 9) — the page shows the record: tab 9 becomes the records hub, the header gets a stop count and a journal-trouble chip, and the journal's requests stay off STOP's registry

**What changed.** `webui/index.html`, and one text in `journal_store.py`.

- Tab 9 «🗂️ سوابق» is the records hub, with seven views. «📒 رویدادها» shows the journal's events by range, category and search, with the CSV link, «✍ یادداشت» and «بیشتر…». «📸 عکس قطعه‌ها» is the evidence grid that was the whole tab, moved unchanged except for a `calibration` option in its two filters and the badge's colour: calibration is neutral, `ok` is green and every other outcome red, as before. «💾 پشتیبان و سلامت سوابق» shows the journal's health, «💾 پشتیبان‌گیری الان», the backup folder and the restore steps. The four views step 10 fills (production, maintenance, measurements, settings) are placeholders.
- The header gets two chips. «🛑 N توقف امروز» is the day's stops in Tehran time, read from `/api/events/summary`, which sums `v_stop` and so leaves `stop.software` out; it opens the events view on today's stops. «⚠ ثبت سوابق» shows only while the record has a problem, and opens banners that each say why they show and what clears them.
- The banner codes are the store's and the service's, word for word, plus the page's own: `journal_down`, `health_refused`, `journal_not_set_up`, `spool_error` and `dropped` (from the server's `journal` block in `/api/status`), and `outbox_dropped`, `outbox_refused`, `storage_unavailable` and `warning_unknown`. None of them disables a button.
- The server's journal state `off` (the journal never started in this run, so nothing is recorded, stops included) has its own urgent banner, `journal_not_set_up`. The first build showed it as `spool_error`, whose text promises up to 20,000 events kept in memory, which `off` does not do. `error` keeps `spool_error`.
- `disk_low` and `disk_critical` name «🧹 آزادسازی فضا» in «📸 عکس قطعه‌ها», the button that exists. The first build named «پاک‌سازی تصاویر», which no control carries. This changes a text the store already had. No classifier row changes, and `CLASSIFIER_VERSION` stays 6.
- Notes wait in this browser's `localStorage` (`smtJournalOutbox`, at most 500) until the service takes them. Each is posted with a uid, so a repeated post of the same note is one row in the service.

**Requests, and STOP.** Every request the page makes to the journal goes through `journalFetch`, which calls the page's `serverFetch` with the journal's own registry, `journalInflight`, and an 8 s timeout. `serverFetch`'s default registry, `inflightFetches`, `abortServerFetches`, and the order in which STOP and Disarm act are all unchanged. So STOP and Disarm never abort a journal request, and a journal request never takes one of the six connections STOP needs to the server. Who sends what:

- `GET /api/health` and `GET /api/events/summary`: every 10 s while the page is visible, one at a time, and at once when the page is shown again or «↻» is pressed.
- `GET /api/kinds`, `GET /api/events` and `GET /api/production/report`: when a view asks.
- `POST /api/note`: the operator's submit, and the outbox's retries of a queued note (on load, every 30 s, after a good health read, and by «ارسال دوباره الان»).
- `POST /api/backup/now`: the operator's press only.

**A choice for review.** `scripts/test_page_stop.mjs` section 9 is unchanged. A first build widened it to allow the journal's `fetch()` outside `serverFetch`. That changed an existing check, so it was withdrawn. The journal's requests now pass through `serverFetch` instead, so the rule holds for them as it does for every request, and STOP still aborts only the server's requests. The other route, STOP aborting the journal's requests too, changes what STOP aborts. **Decided 2026-10-21, by hamed, asked in the gantry thread: no.** STOP and Disarm do not abort the journal's requests, as built. Nothing here changes; the question is closed, and the test that pins it (`scripts/test_page_journal.mjs`: the journal section touches no `inflightFetches`) stays.

**A name not changed here.** The head reset's refusal for a held UDP 6666 stays `head_reports_unheard` (classifier version 6), as committed. The production-cycle branch calls the same condition `board_reports_unbound`. The two are one condition under two names. A merge has to pick one and reconcile the two `CLASSIFIER_VERSION` numbers. That is hamed's decision, and this step changes neither name.

**Residuals, as built.**

- ⚠ The journal is a record and not a safety function: it stops nothing, prevents nothing and detects nothing in time. Nothing on the page is gated on it, and nothing here reads the drives.
- ⚠ «⚠ ثبت سوابق» and the stop count come from the record and the server's journal block. A banner that is absent, or wrong, is not a measurement of the machine. `journal_not_set_up` means the record holds nothing from this run; it does not mean the machine is unsafe.
- ⚠ The events view shows the fixed note «این فهرست سابقه است، نه سامانهٔ ایمنی…» verbatim. The E-stop is the only stop known to reach all three controllers; it is single-channel and a person must press it; and a press is not recorded, because its input reaches no controller.
- ⚠ The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; no software stop is proven to reach the head board's Z lifts (106r's effect is unproven).
- ⚠ STOP does not wait for a journal request, and a slow journal costs the record, not a stop. `/api/backup/now` can take up to 180 s on the service; nothing on the machine's control path waits for it.
- ⚠ A note that is not yet taken by the service stays in this browser. A browser's storage can be cleared, and a note held only there is lost. The page's `storage_unavailable` banner says so when storage cannot be used.

**Tests.** `scripts/test_page_journal.mjs` runs 233 checks: the page's inline script, `boot()` included, in node vm contexts with fake timers and a fake DOM, against a stand-in for the server on localhost:8080, nothing on localhost:8082, a stub of the journal on localhost:8083 and, in its last section, the real `journal_service.py` on 127.0.0.1. New in this step: the stale-reload guard, «بیشتر…» showing a repeated row once, a forced poll with a health request already in flight, the journal section's one request path (`serverFetch` into `journalInflight`, no `fetch()` of its own), the `off` banner and the 0 stop count, the disk label in the markup, and the badge colours. Each guard was mutated and each mutant fails a check: the stale-reload guard, the paging dedupe, the poll guard, the `off` mapping, the badge colour, the zero stop count, and the journal's registry set to the server's. `scripts/test_page_stop.mjs` runs 56 checks. Section 9 is unchanged; new section 9b checks that `JOURNAL` appears once, in `journalFetch`, that `CAM` and `JOURNAL` are pinned to 8082 and 8083, and that every request the page made went to localhost 8080, 8082 or 8083. `scripts/test_journal_store.py` (286 checks) and `scripts/test_journal_service.py` (166 checks) pass on Python 3.13, Python 3.8 and the camera environment (OpenCV 4.10). `scripts/run_ps_tests.ps1` under pwsh 7 on Linux passes 17 of 17. No `.ps1` file changed, so Windows PowerShell 5.1 is not involved.

**Not verified.** No browser has run this page: layout, Persian rendering, the 760 px media query and Edge's behaviour are unverified. The by-hand check on the machine PC is listed in `docs/JOURNAL.md`. Nothing has run on the machine.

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

## 2026-10-21 (step 9) — supervision runs from the main-loop tick, /api/status is answered from a snapshot, the state file is written atomically, and a board that restarts or a gantry stream that goes silent is refused or shown (open for hamed)

**What changed.**
- **Supervision runs from the main-loop tick, not from a page request.** `Invoke-MachineTick` runs four steps, each in
  its own `try`: `Update-BoardReports`, `Update-HeadPing`, `Update-BoardLiveness` and `Invoke-Supervision`. A step that
  throws is recorded as a `server.exception` with route `tick` (`Write-TickFault`), at most once a minute per step (rate
  key `tick.fault:<step>`), and the others still run. None of the four waits.
- **`Invoke-Supervision` checks the gantry while it is live** (armed, a datum set, or the gantry enabled). While the
  gantry is enabled and the ZMC connected, it runs `Test-GantryHealth` every 250 ms and `Sync-Hardware-State` at least
  once a second. `Test-GantryHealth` is the health check moved out of the sync: Y2 still linked (`LINK_AXIS(2)`),
  `Test-EncoderLimits`, and `AXISSTATUS` of axes 0 to 2 against `$axisAlarmMask`. A failure goes through
  `Enter-SafeState`, which stops the machine and disarms it. A `LINK_AXIS(2)` that gets no answer goes to the full
  sync instead, so the existing `zmc_not_answering` path runs unchanged.
- **With a datum set and the machine disarmed, the full sync runs too.** It sends no board frame. Its only ZMC writes
  are the Y2 relink that `Lock-Gantry` sends when the link is down, which the status poll sent at HEAD (decision 1).
- **`/api/status` is answered from the snapshot.** The route runs the full sync first only when the last full sync is
  1 s old or older. Otherwise it answers the state that sync left, with `snapshot_age_ms` saying how old that is. A
  fresh snapshot costs no ZMC call and writes no file. The page can therefore show a state up to 1 s old; the tick, not
  the poll, is what stops the machine.
- **The state file is written atomically.** `Write-JsonAtomic` writes a temp file beside `machine-state.json` (UTF-8
  with a byte-order mark). The temp file is opened `WriteThrough` and flushed; where the runtime has
  `FileStream.Flush(bool)`, it is also flushed to disk, and that overload is looked for at run time rather than assumed.
  The file is then replaced with `File.Replace` (keeping the previous one as `machine-state.json.bak` when asked), or
  moved into place when there is none. A swap that meets an `IOException` is tried again, four times in all, 50 ms apart.
  `Save-MachineState` writes only when the content has changed or 30 s have passed. A failed write is journalled as
  `state.write_failed` (at most once a minute), the previous file stays, and the next sync tries again. A leftover temp
  file is not read.
- **Board restarts.** A `link_up` from the head or the gantry board, outside that board's init window (from its first
  frame to its last, and 5 s after the last), sets `head_needs_reset` or `gantry_board_restarted`. This applies once that
  board has been initialised this session. The window opens in `Invoke-HeadInit` before its first parameter frame, and
  in the gantry-board init route. A `link_up` that arrived before the start of the init that last succeeded for that
  board is not a restart (decision 9). A head reset counts as succeeded when `Invoke-HeadInit` returns ok: at least one
  nozzle reported home, or the head's `P` came (decision 8).
- **Refusals, nothing sent.** While `head_needs_reset` is set, the head commands refuse with `head_rebooted`, before the
  ping check. The bottom-camera route refuses the same way for a calibrated nozzle, before its first gantry move, and
  `Move-NozzleZ` refuses any move of one or more steps, for every caller. While `gantry_board_restarted` is set, the feeder advance, conveyor, clamp,
  rail and pump ON refuse with `gantry_board_restarted`. The pump OFF, both init routes and every stop are not refused.
  The head reset and the gantry-board init are the cure, so they are not gated.
- **Liveness facts shown.** `Update-BoardLiveness` sets `gantry_stream_silent` when the gantry's position stream
  (`x,X,Y,s`) has been silent for more than 1 s since it was first heard. It builds `board_alerts` for the page:
  `port_unbound` (UDP 6666 not bound), `gantry_silent`, `head_restarted` and `gantry_restarted`. A silence is not a
  refusal: the gantry's position on the page stops updating, and nothing else changes.
- **The head ping is kept by the tick.** `Update-HeadPing` sends one asynchronous ping to the head every 2 s and reads it
  at a later pass. A success is trusted for 5 s after it was sent. A ping not finished 5 s after it was sent counts as
  "no answer". `Get-HeadBoardProblem` uses that answer, and pings synchronously only when no answer was read in the last
  2.5 s.
- **Journal.** `board.restarted` (at most one per board every 10 s), `board.stream_silent` and `board.stream_resumed`
  (one per change, the change held until it is written), and `state.write_failed`. `CLASSIFIER_VERSION` is 9.
  `docs/JOURNAL.md` names each of them, and a tick step that throws is a `server.exception` with route `tick`.

**Why.** A board that restarts loses its parameter set (`docs/udp-protocol.md` §10.37, the ok-handshake push), and until
now nothing said so. A stop for an axis alarm or a lost Y2 link waited for the page to poll. `/api/status` cost nine ZMC
round trips on every poll, and the state file was rewritten in place. This step moves the supervision to the tick,
answers the status poll from a snapshot at most a second old, writes the state file so that an interrupted write leaves
the previous file, and refuses the commands that a restarted board would ignore.

**What did not change, on purpose.**
- hamed's ZMC decisions stand as committed. Losing the ZMC while armed still stops and disarms at the next sync, under
  `gantry.zmc_lost_stops` (default true, commit 41ec6e6). The ZMC program restart is watched while armed or with a datum
  (commit fdeb9dc). The plan's text said only `Try-ConnectZmc` while disarmed; keeping fdeb9dc needed the full sync with
  a datum set. See *Decisions for hamed*, 1 and 6.
- The stop core sends the same frames in the same order.
- The state loader reads the same fields as before. `armed` and `gantry_enabled` are not read from the file.
- Nothing about the E-stop, the vendor boards' protocol or the Z log changed.

### Residuals, as built
- ⚠ **The E-stop is single-channel and needs a person.** Nothing stops this machine automatically except software that may
  itself have failed. The supervision added here is software too.
- ⚠ **There is no external device monitoring (EDM), no guard interlock, and no travel limit enforced by a controller or a
  drive.** The soft limits live only in this host.
- ⚠ **Racking (Y1 against Y2) is undetected.** `LINK_AXIS(2)` shows the Y2 link is still in place. It does not show that
  the two motors are in step.
- ⚠ **The vendor boards acknowledge nothing.** `ok`, `OK`, `P` and `p` do not prove a move or a parameter set.
- ⚠ **Whether a board repeats `ok` or `OK` after connect is not established.** `docs/udp-protocol.md` §10.38 says they
  arrive unprompted at connect. It does not say whether a board repeats them later. This step reads a repeat outside an
  init window as a restart. If the boards do repeat them, each repeat refuses the gantry or head motion until the init or
  the reset succeeds: the machine stops being able to move, and does not move blind. The tests cannot settle this. It
  needs one listen on the machine, with nothing sent.
- ⚠ **A restart is detected only when the board announces itself on UDP 6666.** A board that restarts without a `link_up`
  is not detected.
- ⚠ **Supervision runs between requests, not during a busy wait.** Homing, park, the bottom-camera move and the purge do
  not return to the main loop, so no supervision pass runs until they end. `scripts/test_supervision.ps1` confirms from
  the code that the homing cycle does not run the tick. This is as it was before this step, when the status poll was the
  only supervision and was not answered during these waits either.
- ⚠ **Reachability of the head is a ping.** A ping that left this PC and came back says the board's network stack
  answers. It says nothing about its lifts, and it is trusted for 5 s after the last answer, as before.
- ⚠ **The effect of `106r` on a Z lift is unproven.** No software stop is known to reach the head board's Z lifts or
  rotations.
- ⚠ **The state file's swap can be refused by a reader that holds the file.** `journal_service.py` opens
  `machine-state.json` with `open(path, "rb")`, which on Windows does not share delete. A `File.Replace` that meets that
  hold fails with a sharing violation. The server tries four times, 50 ms apart; past that the previous file stays and
  `state.write_failed` is journalled. Whether this happens on the machine PC is not measured. The reader's own handling
  of a held file (count it, read again at the next tick) is unchanged. Letting the reader share delete is a separate
  change, not made here.
- ⚠ **Neither write-through path is verified on the machine PC.** Where the runtime has `FileStream.Flush(bool)`, the
  temp file is flushed to disk; where it has not, only `WriteThrough` applies. Which of the two Windows PowerShell 5.1
  (.NET Framework) has is not established, and the probe is not run there.
- ⚠ **Nothing here has run on the machine or under Windows PowerShell 5.1.**

### Decisions for hamed (not taken here)
1. **The datum keeps the full sync while disarmed.** The plan said only `Try-ConnectZmc` while disarmed. Keeping `fdeb9dc`
   (the ZMC restart is watched while armed or with a datum) needs the full sync whenever a datum is set. That is the
   deviation from the plan's text, and it is kept. The sync sends no board frame in that case (see What changed).
2. **The pump OFF is never refused**, and nor are the init routes or the stops. A refusal on the stop's direction would be
   a stop that can be refused.
3. **The 5 s grace after an init window** (`boardInitGraceMs`) is a number chosen here. It is not in the plan or the
   vendor's software. A board that announces itself late could be read as a restart, or a real restart missed inside the
   grace. Check it on the machine.
4. **A restart flag is set whether or not its journal row is written.** Rows are rate-limited to one per board per 10 s,
   and the held count goes in the next row. The flag is what refuses commands, so it is not rate-limited.
5. **`Test-RunActive` is never set.** The 100 ms cadence it selects for a production run is therefore not in use: the
   health check runs every 250 ms during a run too. Set the flag when the run is built, or remove the branch.
6. **`Sync-Hardware-State` still calls `Try-ConnectZmc` while armed**, when the ZMC is gone and `zmc_lost_stops` is false.
   The plan said this call is never made while armed. It was made at HEAD on every status poll, so it is not new. What is
   new is that the tick now reaches it, at most once every 10 s (the throttle), including while armed, and it can hold the
   tick for the 300 ms ping and `ZMC_OpenEth`'s wait. It is kept: for a machine that `zmc_lost_stops` false leaves armed,
   it is the only way back to the ZMC. Not decided here.
7. **The `ok`/`OK` repeat question** (above). Until one listen settles it, the restart rule stands as written.
8. **A head reset with homing reports and no `P` is complete.** `Invoke-HeadInit` returns ok when at least one nozzle
   reported home or the head's `P` came. `docs/udp-protocol.md` §10.38 calls `P` the end of a reset, so this is a reading
   of it, not a fact. A reset that homed and was not followed by a `P` clears `head_needs_reset`. A reset with neither
   leaves the flag set. Whether the head sends `P` after every reset is not established; check it on the machine.
9. **A `link_up` that arrived before the init that cured a board is not a restart.** When an init or reset returns ok, its
   start time is recorded for that board, and a board report whose arrival time (`mono_ms`) is earlier than that is
   ignored. A report that arrives after the cure is judged as before. The rule stops an announcement made before a
   successful reset from flagging the board again afterwards. The judgment is on arrival, not on when the report was read.

### Found by the tests, and fixed
Two faults in the server, found by `scripts/test_state_file.ps1` and fixed before this entry:
- `Write-JsonAtomic` passed `$null` to `File.Replace` as the backup path. PowerShell passes `$null` to a .NET string as
  `""`, and the replace threw. Its only caller passes `-Backup`, so the running server's state writes were not affected.
  A later caller without `-Backup` would have been. It now passes a real null,
  `[System.Management.Automation.Language.NullString]::Value` (section 4).
- `Save-MachineState` compared JSON built in a hashtable's enumeration order, which can change with how the table was
  filled. An unchanged state could compare unequal and be written again, and the test observed a write caused by a
  change to `last_saved` alone. The keys are now inserted in sorted order (section 5). The test first passed on the broken
  version, by luck of the hash order, so it now adds 30 keys and checks eight seeded orders.

The harness `scripts/test_safe_state_output.ps1` failed on the new helpers that `Sync-Hardware-State` now calls. Its list of
functions to load is updated (`Test-GantryHealth`, `Save-MachineState`, `Write-JsonAtomic`, `Test-JournalRate`). Its list of
routines that must not emit is extended with `Invoke-Supervision`, `Update-BoardLiveness`, `Update-HeadPing` and
`Invoke-MachineTick`, which reach `Enter-SafeState` through `Test-GantryHealth`. The server is unchanged by those edits.

### Found in review, and fixed
- The bottom-camera route (`/api/calibration/move-to-bottom-cam`) sent a Z move for a calibrated nozzle without the head
  gate, so a head flagged `head_needs_reset` could be moved. It now refuses with `head_rebooted` before its first gantry
  move, and `Move-NozzleZ` refuses any move of one or more steps, for every caller.
- An exception inside `Invoke-HeadInit` left its init window open, so a head `OK` that arrived later could be read as no
  restart. A `finally` now closes the window on every exit, a throw included.
- A `link_up` that arrived before the start of the init that cured the board was judged as a restart. It is now ignored
  (decision 9).
- `Write-JsonAtomic` opened its temp file without `WriteThrough` and did not retry a swap that met a held file. It now
  does both, and probes for `Flush(bool)` at run time.

### Tests
- `scripts/test_supervision.ps1`: 112 of 112 under pwsh 7.4.6.
- `scripts/test_state_file.ps1`: 42 of 42 under pwsh 7.4.6.
- Mutants of the server, each with one fix undone, were run from scratch copies passed as `-Server`; the repository file
  was not changed. Each was caught: the `Move-NozzleZ` gate (`test_supervision.ps1`, 1 check failed), the bottom-camera
  gate (4), the `finally` that closes the init window (4), the cured-before-init check (1), `WriteThrough` (1 in
  `test_state_file.ps1`) and the swap retry (3 in `test_state_file.ps1`).
- `scripts/test_safe_state_output.ps1`: all pass.
- `scripts/run_ps_tests.ps1` under pwsh 7.4.6, under `flock`: 18 of 18 passed, 0 failed. That includes
  `test_page_board_reports.mjs` and `test_page_stop.mjs`.
- `scripts/test_journal_store.py` and `scripts/test_journal_service.py` pass on python3 (3.13.16), on the `cv4env`
  interpreter and on python3.8. The reclassify check pins `CLASSIFIER_VERSION` to 9.
- Not exercised: `Invoke-HeadInit` runs under stubs in tests 17 to 19 (a throw, a cured board, a reset with no `P`), and
  its window pairing is also checked statically (section 16). The real `Try-ConnectZmc` throttle (10 s, wall clock) is
  stubbed. `Invoke-HeadPingNow`'s real datagram is stubbed. Sync's ping of 127.0.0.1 is real. Nothing ran under Windows
  PowerShell 5.1 or on the machine PC, so `scripts/run_ps_tests.ps1` has not been run there, and the `Flush(bool)` path is
  unverified on .NET Framework.

## 2026-10-20 (step 10) — a STOP has a second door, on Port+1, that answers from a thread of its own and does not wait for the main thread (open for hamed)

**What changed.**
- **A second door for STOP.** The server listens on `localhost:(Port+1)` (8081, or 8086 after the 8085 fallback) in a
  runspace of its own (`$stopSentinelWorker`, started by the top-level statements, never by a function). It serves
  `POST /stop` and nothing else. An `Origin` other than `http://localhost:Port` or `http://127.0.0.1:Port` is answered 403
  and sends nothing, and so is a `Sec-Fetch-Site` other than `same-origin`, `same-site` or `none`. One difference from the
  main server's check (`Test-IsForbiddenRequest`): `same-site` is accepted here, as the plan specifies, where the main
  server refuses it. That is harmless because a browser sends its page's `Origin` with a POST, and a page on another
  localhost port has an `Origin` the origin check refuses. An accepted POST halts the feeder queue and sends `01<n>k` for
  each queued feeder, `106r` to the head board, the closing frame `00<n+12>q` of each open blow pair, and `101n`, `102n`,
  `106r` to the gantry board, each on a socket of the door's own. It then answers 202, and the answer says how many of those
  frames did not leave this PC. It never calls `zmotion.dll` and never touches `$machineState`.
- **The main thread carries the rest of the stop out.** `Invoke-SentinelStopIfRequested` runs the stop core under cause
  `sentinel_stop`, so the stop core's board frames go again after the main thread's last command, and `RAPIDSTOP(2)` and
  `WDOG=0` follow. It is called at the top of each pass of the main loop, before each queued request is served, in each tick,
  and in `Test-StopRequested`. `Test-StopRequested` is what the production waits that check for a STOP are built on:
  `Wait-IdleServingStop` (the park, the bottom-camera move, the move to the stop position and the homing searches),
  `Wait-SlicesServingStop` (the purge's gap and blow time) and the head reset's loop. `Wait-AxesIdle` has no production caller;
  the test drives it.
- **Failures in the carry-out are recorded and do not stop the stop.** A queued state-changing request is refused first, as
  one queued behind a STOP is (`Remove-QueuedBySentinelStop`). A failure there is recorded as `server.exception` with route
  `/stop`, and the stop still runs. A failure that escapes the stop after its frames and its ZMC calls is recorded the same
  way, and the STOP is marked handled. It is not retried (decision 6).
- **The page sends the door a STOP beside `/api/stop`.** `emergencyStop` aborts the page's own requests, then POSTs
  `stop_port/stop` (`no-cors`, `keepalive`, sent as a stop, so it is never aborted) and `/api/stop` together. When the
  status says the door is not listening, only `/api/stop` goes, and the job log says so in Persian.
- **The launcher's window-close step posts to the door** before its disarm, in a try of its own, so a failed POST cannot
  skip the disarm.
- **`/api/status` reports** `stop_port`, `sentinel_ok`, `sentinel_code`, `sentinel_refused` and `sentinel_refused_dropped`
  (refusals the door could not keep for the tick). It reads only and makes no ZMC call.
- **The journal** records the door's carry-out as `safe_state` with cause `sentinel_stop` (a cause the journal already had),
  and as `stop.software` with `data.via` = `sentinel`, the door's frames first in `frames_sent`. Each refused POST is
  `request.forbidden` with path `/stop`, at the rate limit of the other cross-origin refusals. The door keeps 64 refusals
  for the tick and counts the rest.

### ⚠ Residuals, as built
- **Not a safety function.** The door sends the same frames the stop core sends, none of them is acknowledged, and the door
  reaches the ZMC only through the main thread, a little later. On the test's clock, over four runs of the final test, the
  first board frame of a warm door's STOP arrived 7 to 9 ms after the POST; in `Wait-AxesIdle`, RAPIDSTOP(2) followed the
  POST by 57 to 59 ms, and the wait ended 360 to 362 ms after it (the 300 ms `WDOG=0` wait is inside that). One run of the
  same wait before the review gave 22.5 ms, the phase of its 50 ms poll deciding where the figure falls.
- **The window is not one poll.** Board frames and the 202 leave at once. `RAPIDSTOP(2)` and `WDOG=0` wait for the request
  the main thread is serving, and the door is looked at again only when that request reaches a check: a wait's poll (every
  10 ms in `Wait-IdleServingStop` and `Wait-SlicesServingStop`, every 50 ms in `Wait-AxesIdle`), a queue check between
  requests, or the head reset's loop. Between checks a handler runs its own sequence, and two cases have no check between
  their steps at all. (1) `Invoke-HeadInit` sends eight parameter frames (8 ms apart), twelve nozzle frames (5 ms apart) and
  then `101w`, and only after those (about 125 ms of sleeps) checks for a STOP. A door STOP that lands there is followed on
  the wire by those frames and the reset command, and the main thread's stop frames come after them. (2) A handler that
  makes several ZMC calls with no check between them, each up to its 1000 ms timeout. The homing route's write-back of its
  saved parameters (`Invoke-GantryHome`) is the case `Stop-HomingSearch` times at about 16 s when the ZMC has stopped
  answering. Until step 12 refuses actuator commands while `requested > handled`, an actuator command served in these windows
  still runs.
- **Any process on this PC that can reach localhost can stop the machine through Port+1.** That is accepted, because a stop
  is the harmless direction. It is a new entry point with no authentication. The origin and site checks stop a web page in
  another tab; they do not stop a local program.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known to
  reach all three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or drive
  enforces a travel limit (the soft limits live only in this host). Racking (Y1 against Y2) is undetected. The vendor boards
  acknowledge nothing, so a Z height is a belief. No software stop is proven to reach the head board's Z lifts: the effect of
  106r is unproven.
- **If Port+1 is held by another program, the door is off and STOP goes by the main port only.** The door reports
  `port_held` and tries again once a second. The page warns when it sends a STOP without a door.
- **A press runs the full stop twice.** Both runs sent real frames. See decision 3.

### Decisions for hamed (not taken here)
1. **The date.** This entry is dated 2026-10-20 as the step's brief asks, though it was written on 2026-10-21, after the
   step 9 entry. Change it if the date should be the day of the work.
2. **The door's stop carries no fault 902.** `VIA_902` reads `api/stop` and `homing_watch_stop` only, so the press's own
   `/api/stop` carries it. If only the door's STOP were served, the journal would show no 902 for that press.
3. **A press runs the full stop twice, and the journal has two safe states.** The page's press sends the door a STOP and
   `/api/stop`. The door's carry-out runs the stop core under `sentinel_stop`, and the queued `/api/stop` then runs it again
   under `software_stop`: `RAPIDSTOP(2)`, the 300 ms `WDOG=0` wait, the Y2 relink (unless `WDOG=0` was slow), and both sets
   of board frames all run twice. Measured with a ZMC stub that answers at once, the door's carry-out took 302 to 303 ms and
   `/api/stop`'s own full stop took 305 to 308 ms, and `RAPIDSTOP(2)` was sent twice. The journal records both and merges
   neither, because merging needs a rule for which request a door STOP belongs to. Answering a `/api/stop` that arrives with a
   door STOP from the carry-out, with no second ZMC sequence, would save about 300 ms. That is hamed's call, not taken here.
4. **The launcher's POST to Port+1** is kept with the disarm. Drop it and the close step is what it was before.
5. **`not_started` when the door's senders do not load**, not a new code, so the page's existing table covers it.
6. **A carry-out whose bookkeeping throws is not retried.** The STOP is marked handled once the stop has been attempted, and
   the failure is journaled as `server.exception` with route `/stop`. A retry would repeat the board frames and the
   `safe_state` record every 50 ms until the throw stopped. The other policy is to retry until the stop completes: if the
   throw came before `RAPIDSTOP(2)`, that retry is the only way this STOP reaches the ZMC, at the cost of repeated frames
   and records for as long as the throw lasts. Hamed to choose.

### Found by the tests, and fixed
- The first STOP a door sends in a process costs about 67 ms (the runtime's first-call costs on its runspace), against
  the 50 ms bound. The test now sends a warm-up STOP first, which the main thread carries out before the measured one.
  A cold door is not in the bound.
- A local named `$code` in the door's bind-code helper matched the scan in `test_page_board_reports.mjs`, which takes
  `code = "..."` for a refusal code. The local is now `$problem`, and the door's `senders_missing` became `not_started`.
- PowerShell wraps a failed `HttpListener.Start` in a `MethodInvocationException`, so `port_held` was not recognised.
  The helper now looks inside the wrapper and matches "conflicts with an existing registration" as well as the codes.
- In review, the carry-out's four call sites had no test that ran them. The test now runs `Test-StopRequested` with a door
  STOP served in it, `Wait-SlicesServingStop` (the purge's wait) and `Wait-GantryServingStop` (the park's wait) against the
  real door, and checks the tick, the top of the pass and the drain against the file's syntax tree.
- In review, the queue refusal ran before the stop's `try`, so a throw there kept the STOP from running. It now runs inside
  the try, and a throw there is recorded while the stop still runs.
- In review, the door's head port was the literal 2000 in its table. It is now the server's `$headPort`, which
  `Send-Head-Udp` reads.
- In review, the comment said the site check was the main server's. It is not: same-site is accepted here. The comment now
  says so, and the origin edge cases are tested.
- In review, the residual named `Wait-AxesIdle` as a production wait. It has no caller. The production waits are listed above.
- In review, the 202 body said the frames had been sent when a send had failed. It now says how many did not leave this PC.
- In review, the launcher's door POST had no automated check. It now has one, against the launcher's syntax tree.

### Tests
- `scripts/test_stop_sentinel.ps1`: 107 of 107 under pwsh 7.4.6 on Linux, four runs of the final file. The door, the real
  board senders, the readers and the main thread's waits run for real; the ZMC and the journal are stubs.
- The same file run against deliberately broken copies of the server and the launcher. Each copy fails it: the door's
  carry-out removed from `Test-StopRequested`, from the tick, from the drain and from the top of the pass; the origin
  check made a substring match; the head port made a literal; `port_denied` reported as `port_held`; `sentinel_ok` forced
  true for an unbound door; the queue refusal left unprotected; a bookkeeping failure not journaled; the 202 answer always
  saying the frames were sent; the cap of 64 refusals raised to 65; the launcher's POST moved after the disarm; the
  launcher's POST without a try of its own.
- `scripts/test_page_stop.mjs`: 64 of 64 under node 22. The page's behaviour is unchanged here; only a comment was narrowed.
- Not run: Windows PowerShell 5.1 x86 on the machine PC, where the runspaces, `BeginGetContext`/`WaitOne` and port 8081 are
  exercised. The bounds above are for pwsh 7.4.6 on Linux and say nothing about 5.1 on Windows.

### Not yet
- `scripts/run_ps_tests.ps1` under Windows PowerShell 5.1 x86 on the machine PC.
- A press with a hand on the E-stop, with the ZMC and both boards connected, to see the door's frames arrive and the drives
  stop. Logged here before any claim about the machine.
- Step 12: the actuator routes refuse while a door STOP waits.

## 2026-10-21 (step 11) — server start sends RAPIDSTOP(2), WDOG=0 and every feeder's rest frame (owner's default; open for hamed)

**Owner's answer, 2026-10-21 (decision 1 below).** The 80 feeder frames go *with a gap*, not back to back. He named no
figure. The default taken for him is **50 ms**, set by `gantry.feeder_rest_gap_ms` in `machine-state.json` (a number,
clamped to 0..100 when loaded; 0 is the old burst). 50 ms is the vendor's own interval between the frames of one feeder's
stroke: the `间隔时间` column of the factory feeder file is 50 ms on 63 of its 64 configured lanes and 100 ms on one
(`smt-migration/src/feeder.rs`, column 7 of `fdsj.txt`). It is also inside the 5 to 58 ms the vendor pauses at the other
sites that pause between frames to one board (`docs/udp-protocol.md`: 5, 8, 38 and 58 ms). Neither figure was measured on
the gantry board, and a solenoid's interval is not proof of the spacing the board needs between datagrams to different
feeders. The rest of this entry is the step as first built and is otherwise unchanged.

**What changed.**
- **A server start sends frames it did not send before.** `Invoke-StartRestState` runs once, from the top level, after the
  first connection attempt and before `Sync-Hardware-State` and the HTTP listener. If the ZMC is connected, it reads
  `?WDOG` as found, sends `RAPIDSTOP(2)`, waits 300 ms, and sends `WDOG=0`. Then it sends `01<n>k` to the gantry board for
  n = 1..80, `gantry.feeder_rest_gap_ms` apart (50 ms by default, no pause after the last), whether or not the ZMC is
  connected, and sends a frame once more when its first send fails. A stop's own rest frames are never delayed. Until now
  `WDOG=0` was sent only by `Disable-Drives`; `Enable-Drives` sends `WDOG=1`.
- **One ZMC query more than the plan named.** The plan named `RAPIDSTOP(2)` and `WDOG=0`. The block also reads `?WDOG`
  before them, so that `server.start` records WDOG as found. Without that read, `wdog_at_start` would show the value after
  `WDOG=0` had cleared it, and the state as found, which is the evidence for drives left enabled by a crashed session,
  would be lost. The read is a query and changes nothing on the controller.
- **Not sent, on purpose.** The vacuum (`00<n>q`, `00<n>k`, `10188q`, `10188k`, the blow pairs) and the head board's
  `106r`. The owner's default leaves the vacuum alone, because a dropped part is worse than a held one. Nothing at start
  reads a head or a pump back.
- **No Y2 relink at start.** `Disable-Drives` relinks Y2 after `WDOG=0`; the start block does not. A successful connection
  relinks Y2 by itself once `Lock-Gantry` exists, so the start's one extra connection attempt, made when the ZMC was not
  connected at the first, is made with `Try-ConnectZmc -NoRelink`. `Sync-Hardware-State` relinks Y2 later on the same
  start when the gantry is off and the link is down, as it does at any sync. The 300 ms wait is copied from the stop core;
  the code does not record why it is 300 ms.
- **A ZMC that is not connected is sent no command.** The block still sends the 80 feeder frames. Before the block, the
  start makes the connection attempt that `Sync-Hardware-State` would otherwise make first, so the block sees its result.
  `Try-ConnectZmc` is throttled to one attempt per ten seconds. A ZMC that becomes reachable only after the listener starts
  is not sent this block.
- **Start-up delay.** The block runs before the listener starts, so no HTTP request is served until it returns, the STOP
  door included. A connected block takes up to about 3.3 s when the ZMC answers none of its three calls (1000 ms each, and
  the 300 ms wait), plus the 79 pauses between the feeder frames. Those are nominal figures: about 4 s at the default
  50 ms, and at least 7.9 s at the 100 ms ceiling (`Start-Sleep` never returns early, and on Linux overshot by 0.6 to 6 %),
  which is why the setting is clamped there. The extra connection attempt may add a ping of up to 300 ms and, when the
  ping answers, a `ZMC_OpenEth` call. In all, about 7.6 s by nominal reckoning at the default and 11.5 s at the ceiling,
  with the ZMC answering none of its calls. `Launch-SMT-Studio.ps1` waits 40 s for the server to answer. None of this was
  measured on the machine PC.
- **The journal.** `server.start` gains `wdog_cleared` (true only when `WDOG=0` returned 0) and `feeders_rested` (frames
  that left this PC, not frames a board received). `wdog_at_start` is now the as-found read when the block ran. The two
  new fields are `false` and `0` when the block did not run. No event kind was added. A nonzero return code from
  `?WDOG`, `RAPIDSTOP(2)` or `WDOG=0` is recorded as `zmc.execute_error`, subject to that kind's ten-second throttle.
- **The console** prints one `Start:` line saying which ZMC commands were attempted, what each returned, and how many
  feeder frames left this PC.
- **The feeder worker's residual is kept word for word.** A line after it says step 11 narrows the window and does not
  close it, and that this assumes `k` is the rest state. The residual was not softened to make room for that line.

### Deviations from the plan
- The plan says the step "closes" the server-killed-between-`q`-and-`k` residual. This entry says it **narrows** it. A ⚠
  residual is not softened by a software change, so the feeder residual stands word for word.
- The plan named two ZMC calls for the block. It has three: `?WDOG` first, as above.
- The plan made no second connection attempt. The block needs its result, so the attempt is made, with `-NoRelink`.
- The plan's test asked for "exactly two calls". It now asks for three, with the read first.
- The entry's title names what is sent, not that the machine is left stopped, because a program in task 0 is not stopped
  (see the residuals).
- The console line is not in the plan. It is one line.
- Each failed rest frame is sent once more. The repository's rule for a stop's rest frames says so; the plan says nothing
  about retries.

### ⚠ Residuals, as built
- **Not a safety function.** Nothing here is acknowledged. The ZMC answers its commands; the vendor boards acknowledge
  nothing, so `feeders_rested` counts frames that left this PC.
- **A program in task 0 is not stopped.** The vendor's `MAIN.BAS` runs in task 0 from every boot, so task 0 running is
  the normal state before arming. This block does not read or stop it. The code elsewhere says that `RAPIDSTOP(2)` and
  `WDOG=0` do not stop it and that arming does (`Sync-Hardware-State`'s restart branch). So a restart with that program
  running is not stopped by this block, and nothing at start reads `?*task`.
- **Effects not measured.** Whether `RAPIDSTOP(2)` halts a move the ZMC is already running is not known. Whether `WDOG=0`
  removes drive enable is not known. `wdog_cleared` is the return code of `WDOG=0` and nothing more.
- **The feeders' rest state is assumed.** `k` is treated as the rest state because it is the first and last frame of the
  vendor's stroke `k, q, k` (`docs/udp-protocol.md` 10.21), and the owner's stroke video has not been checked. If `k`
  energises a feeder, every server start energises all 80 feeders, and every rest frame in the server is wrong with it.
  This is the largest unmeasured assumption in the step.
- **Pacing not measured.** Whether the gantry board takes 80 datagrams 50 ms apart, or back to back (`feeder_rest_gap_ms`
  0), is not known; the owner asked for a gap and the figure is a default. The vendor's recorded bursts are twelve, its
  own spacing between the frames of one feeder is 50 ms (100 ms on one lane), and where it pauses elsewhere between
  frames to one board it pauses 5 to 58 ms (`docs/udp-protocol.md`). Nothing acknowledges a frame, so a frame the board
  drops at any gap is not seen.
- **A restart is meant to stop a running machine.** Each server start sends `RAPIDSTOP(2)` and `WDOG=0` when the ZMC is
  connected, and sends the feeders to rest. That is the owner's default. Whether `RAPIDSTOP(2)` halts a move already under
  way is the unmeasured effect above, and a task-0 program is not stopped, so a restart during a run may not stop the
  motion. It is not a safety function.
- **Feeder residual narrowed, not closed.** A solenoid left energised by a killed server stays energised until the next
  server start, and only if those frames arrive and `k` is the rest state. Nothing turns off a solenoid that a killed
  server left energised, while the server runs.
- **Vacuum.** A server killed during a session leaves the vacuum as it was. This block does not change that.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known
  to reach all three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or
  drive enforces a travel limit (the soft limits live only in this host). Racking (Y1 against Y2) is undetected. The
  vendor boards acknowledge nothing, so a Z height is a belief. No software stop is proven to reach the head board's Z
  lifts: the effect of 106r is unproven.

### Decisions for hamed (not taken here)
1. **Pacing of the 80 feeder frames.** ✓ *Answered 2026-10-21: with a gap.* He gave no figure, so 50 ms (the vendor's own
   feeder interval) was chosen here and has not been confirmed by him. It is `gantry.feeder_rest_gap_ms`, clamped 0..100.
   Whether the board takes the frames at that gap is unmeasured. To change it, stop the server and edit the figure in
   `machine-state.json`'s `gantry` section: the server reads it once at start, and the key appears in the file after the
   first save that follows this change.
2. **The 300 ms wait.** It is the stop core's figure, and its reason is not recorded in the code. Keep it, or measure a
   shorter one.
3. **A ZMC that comes up after the listener starts** is not sent the block. Run the block again on connection, or leave
   the start as it is.
4. **A restart during a run.** It is meant to halt motion (owner's default), but `RAPIDSTOP(2)` is not known to halt a
   move under way, and a task-0 program is not stopped. The owner should confirm that a restart may stop a running job,
   and decide whether the start should also stop task 0.
5. **Reading `?*task` at start.** Not done. It would not stop a program, and task 0 runs at every boot, so it would show
   running in the normal case. If hamed wants the journal to show a program in task 0 at start, it is a read to add, and
   the plan's call list would be amended.
6. **The vacuum at start.** Left alone (owner's default). A drop, or a held part from a crashed session, is still possible.
7. **The date.** This entry is dated 2026-10-21, the day of the work.

### Tests
- `scripts/test_server_start.ps1`: 79 of 79 under pwsh 7.4.6 on Linux, failures 0. It checks the block's placement and
  text; the ZMC sequence and its guard; the 300 ms wait; the `?WDOG` read as found; the return codes of `?WDOG`,
  `RAPIDSTOP(2)` and `WDOG=0`; the feeder frames (80 when connected and when not, and a retry for each failed frame); the
  `-NoRelink` attempt, with no relink command before `RAPIDSTOP(2)`, and the default attempt, which does relink (so the
  check can fail); the console line, run on the block's result; the journal fields; and the residual text. For the gap
  (the owner's answer): `Get-FeederRestGapMs` on its inputs, also under a comma-decimal culture; the exact interleaving
  of frames and pauses, with 79 pauses and none after the last, one pause per feeder and not per retry, and the 300 ms wait
  once and first; a gap of 0; the gap really waited (25 ms, on a stopwatch, with a tolerance for Windows' timer tick);
  `Start-Sleep` in the test bound like the real cmdlet, so a seconds-for-milliseconds slip in the server fails; where the
  helper, the config block, the loader and the start block sit in the file; and the config default and the loader, run
  from the server's own text, on JSON and typed values (an int, a long, a double, a decimal, a big integer and a date,
  because Windows PowerShell 5.1 returns a fraction as a decimal and pwsh 7 a huge integer as a big integer).
- Mutation check: 32 deliberately broken copies of `webui-server.ps1`, each run through the same test. Every copy exits
  non-zero. 31 report a failure count; the one that calls `Disable-Drives` stops with an error, because the test does not
  load that function. The copies cover the call without `-NoRelink`, the relink ignoring `-NoRelink`, a missing `?WDOG`
  read, `WDOG=1`, `wdog_cleared` always true, the return code not cleared, no retry, 79 feeders, a 100 ms wait, a head or
  vacuum frame sent, output written from the block, a relink or a `RAPIDSTOP(2)` missing, ZMC frames when not connected,
  the console line's wording and its branches, the journal reading WDOG after the clear, the journal fields dropped, the
  residuals softened or dropped, the feeder residual reworded to closed, and the step 11 narrowing line dropped. The gap
  change was checked the same way with copies (no pause, a pause after the last frame or one frame early, a pause per
  retry, a wrong default or ceiling or floor, NaN or an infinity not caught, a rounding change, a culture-dependent parse,
  the loader taking only some numeric types or any type or a raw cast, the setting ignored or not clamped at the call, a
  seconds-for-milliseconds slip, the function defined after the loader, the start block moved above the config or the
  loader, the gap not recorded, and the comment lines dropped): every copy fails the test.
- `scripts/test_journal_store.py` and `scripts/test_journal_service.py`: exit 0 under python3 3.13, python3.8 and the
  cv4env Python 3.13.
- `scripts/run_ps_tests.ps1` (every PowerShell test and every page test, under the suite lock): exit 0, 20 passed and 0
  failed under pwsh 7.4.6 on Linux.
- Not run: Windows PowerShell 5.1, where the server runs on the machine PC.

### Not yet
- `scripts/run_ps_tests.ps1` under Windows PowerShell 5.1 on the machine PC.
- A start with the ZMC and both boards connected, with a hand on the E-stop, to see the 80 frames arrive, the drives stop,
  and the value of `WDOG`. Logged here before any claim about the machine.
- Measurements for decisions 1, 2 and 4, the effect of `RAPIDSTOP(2)` on a running move, and whether `k` is the rest state
  (the owner's stroke video).

## 2026-10-21 (step 12) — gantry moves, vacuum, rotation, blow and lamps are top-level functions that check the ZMC's return code and read back the gantry's arrival; a STOP refuses what switches on or moves (open for hamed)

**What changed.**
- **A MOVE the ZMC refuses is refused here.** `Start-GantryMoveTo` is top level, and `/api/moveto` calls it. Each axis's
  MOVE goes through `Invoke-GantryMoveCommand`. A MOVE whose return code is nonzero, or absent, refuses the request
  (`ZMC refused MOVE (rc N) on axis N` or `ZMC not answering: ...`), and `CANCEL(0)` and `CANCEL(1)` are sent. Before this
  step the route sent the MOVEs and answered with the new state whatever the ZMC returned.
- **Arrival is read back.** After both MOVEs are accepted, the target is awaited. `Invoke-GantryArrivalCheck` runs on the
  main-loop tick and `Test-GantryArrived` judges it. It has arrived when both `?IDLE` read -1 and both `?DPOS` equal the
  target exactly. It is not judged before the predicted trapezoid time, because an axis can read idle before its move
  has begun. Idle and off target after the prediction is journaled as `gantry.move_error` and the target is forgotten.
  Not arrived by the deadline (1000 ms plus twice the predicted time) takes a STOP with cause `move_timeout`.
- **The position is read fresh.** `?DPOS(0)` and `?DPOS(1)` are read before the targets are computed, so the travel check
  uses the controller's position and not the status poll's copy. A position that does not read as a number refuses
  (`ZMC not answering: the gantry position (?DPOS) could not be read. Nothing was sent.`).
- **A frame that did not leave this PC is refused.** `/api/head/valve` (ON and OFF), `/api/head/all-valves` (names the
  nozzle whose frame did not leave), `/api/head/r`, `/api/nozzle/rotate-deg`, `/api/nozzle/align-component`,
  `/api/camera/light` and the purge's vacuum-off frame. The belief each one holds changes only when its frame left, with
  one exception: a blow valve's belief is set open only when its opening frame left, and a blow whose closing frame did
  not leave is believed open (the conservative side; it stays registered for the next STOP). HEAD changed the belief and
  answered success whatever the send did. A purge whose vacuum-off frame did not leave sends no blow.
- **A STOP refuses what switches on or moves.** `Get-StopRefusal` refuses with code `stop_pending` while a STOP the second
  door accepted has not been carried out, and with `stop_halted` while the machine is halted by a STOP until ARM. It
  covers every move, every valve ON, every rotation, a purge, and a lamp ON. A close is never refused: valve OFF, lamp OFF
  and all-valves OFF still send. The gate is checked where a motion is commanded, not only at the entry of
  `Start-GantryMoveTo`: after the profile's ZMC writes and before each MOVE, and inside `Move-NozzleR`, `Start-BlowPair` and
  the vacuum open of `Send-VacuumFrame`. A MOVE the ZMC accepted before a later check refused is cancelled on both axes.
- **A blow pair a STOP left open is closed by the stop core.** The purge registers the pair in `$script:blowOpen` before
  its opening frame leaves, and `Invoke-Stop` sends the closing `00<n+12>q` (the second door already did this for the
  nozzles it holds). A nozzle is forgotten only when its closing frame left this PC.
- **Purge order.** The vacuum-off frame goes first, and the blow opens only if it left.
- **Lamps.** `Set-Lamp` changes a lamp's state only when its frame left. Upper and top send `1025q` (on) and `1025k`
  (off) to the head board. Lower and bottom send `10190q` and `10190k` to the gantry board. Both sends both.
- **The R rotation.** `Move-NozzleR` keeps 17.778 steps per degree from the rotate route (6400 steps per 360 degrees). It is
  labelled an assumption, not a measurement.
- **Journal.** `CLASSIFIER_VERSION` 9 to 10. New refusal causes `zmc_refused`, `stop_pending` and `stop_halted`.
  `move_timeout` also matches `Gantry move did not arrive within`. New event kind `gantry.move_error` (zmc, warning).
  A nonzero return code is journaled as `zmc.execute_error`, which exists and is rate-limited per command head.
- **The page.** `REFUSAL_CODE_FA` has `stop_pending` and `stop_halted`. `REFUSAL_FA` has the new texts.
- **Not changed.** `/api/jog`, `/api/park`, `/api/datum/home` (its MOVEs to the factory stop position) and
  `/api/calibration/move-to-bottom-cam` (its MOVEs, and its lamp frame `10190q` to the gantry board) still send their
  MOVEs and frames inline. They have no STOP gate (`stop_pending` and `stop_halted` do not refuse them), no return-code
  check and no arrival read-back. `/api/head/z*` is unchanged.

### Deviations from the plan
- `Start-GantryMoveTo` returns a refusal record `{text, code}`, or `$null`, not a string. The page's stable code
  (`stop_pending`, `stop_halted`) then reaches the answer. The texts are the ones the plan names.
- `?DPOS` is read before the travel check. The plan puts the travel check (step 4) before the position read (step 5), but
  the check needs the real move length, and the move length needs the position.
- A refused MOVE cancels both axes. The plan cancels the other axis. Cancelling the refused axis too leaves nothing moving
  whichever MOVE the ZMC refused.
- The blow frames are the exception to "refused": a blow frame that did not leave is said in the route's last line
  (`Purge on nozzle N: its opening frame did not leave this PC...` or `...closing frame...`), and the route still answers
  with the state. The vacuum-off frame is refused.
- `Set-Lamp` takes `top`, `bottom` and `both` as well as `upper` and `lower`, as HEAD did. The plan named only the two.
- `Test-GantryReady` is a wrapper around `Get-GantryReadyProblem`, as the plan says. The wrapper also serves `/api/jog` and
  `/api/park`, which get the same texts. The stop gate is in `Start-GantryMoveTo`, not in the shared check, so jog and park
  get no new stop refusal (see the residuals).
- The deadline is 1000 ms plus twice the predicted trapezoid time, as the plan says. The figure is not measured.
- `/api/moveto` calls `Test-GantryReady` and then `Sync-Hardware-State` before `Start-GantryMoveTo`, as HEAD did (review of
  2026-10-21, third review: the first version of this step synced after the MOVEs only, so a refusal was answered from a
  stale status copy and the lost-ZMC stop a sync runs was left to the next tick). The checks still read the position from
  the controller (`?DPOS`) for the travel check.
- Jog, park, the homing stop-position move and the bottom-camera move are not routed through `Start-GantryMoveTo`, and this
  was not done in the review of 2026-10-21 either. None is in the plan's step-12 list, and routing them changes what they
  do: jog's soft-limit exception for a move back inside the limits, park's 200 and 120 mm/s caps with its own 30 s waits and
  `Enter-SafeState`, the homing sequence's own stop-position move, and the bottom camera's lowering sequence. That is
  hamed's decision (decision 2 below), not a fix to make inside this step.

### ⚠ Residuals, as built
- **Precondition not verified: the MOVE return code.** Whether an ordinary MOVE answers 0 on this ZMC is not known. The
  journal's `zmc.execute_error` rows were not available when this was written, so nothing in the repository records a
  live MOVE's return code. If ordinary MOVEs answer nonzero, every `/api/moveto` is refused with `ZMC refused MOVE`, and
  every refused move is followed by two CANCELs. Whether a MOVE that answered nonzero had already moved an axis is not
  known, and the CANCELs, whose answers are not read, are the only thing that stops such a move. A refused move is
  therefore not proof that the axis stayed still. **Before this step ships, read the journal's `zmc.execute_error` rows for `MOVE(` commands. If an ordinary
  move shows a nonzero rc, stop and revisit the MOVE check.** Not verified on the machine. Until that reading is taken, the
  gantry-move path (`/api/moveto`, the only caller of `Start-GantryMoveTo` at this commit) is not to be deployed to the
  machine: this commit is for review, and the review that asked for this entry asked for that too. The
  check cannot be made offline, and the code was not changed to guess at the answer.
- **Arrival is a belief about the carriage.** `?IDLE` and `?DPOS` are the controller's counters. No encoder is wired, so a
  counter that reads the target is not a measurement of where the nozzles are. Racking (Y1 against Y2) is undetected, so
  an arrival that reads true does not show that both sides arrived where the other did.
- **The blow belief can read open after a STOP.** The stop core runs on the second door's thread as well, which has no
  access to the main thread's valve beliefs. After a STOP closes a blow, `machineState.valves["b_n"]` may still read true
  until the next purge refreshes it from `$script:blowOpen`. The nozzle grid shows it. The belief drives no decision.
- **Jog, park, the homing stop-position move and the bottom-camera move are outside the new checks.** They keep their inline
  MOVEs. They are not refused under `stop_pending` or `stop_halted`, and their MOVEs are not return-code checked or arrival
  read back. A STOP the second door accepts while one of their own ZMC reads runs is followed by their MOVE. The stop core
  then sends RAPIDSTOP(2) after it, so the MOVE runs until that stop is served, which is the same window the gate narrows
  for `Start-GantryMoveTo`.
- **The STOP window, narrowed and not closed.** A STOP the second door accepts while `Start-GantryMoveTo` is between two of
  its gate checks is no longer followed by its MOVE, because each MOVE is preceded by a check. A STOP accepted in the
  microseconds between the last check and the send is still followed by that MOVE. The MOVE then runs until the stop core's
  RAPIDSTOP(2), which the main thread sends when it serves that STOP. Nothing here is a hardware interlock.
- **A blow frame that did not leave** is said in the route's answer text. It is not a refusal, so the page can show the
  purge as answered. The closing frame is retried by the next STOP, while the nozzle stays registered.
- **Feeders and the vacuum at a STOP** are unchanged. The stop core sends no vacuum frame, so a nozzle whose vacuum is ON
  before a STOP stays ON after it.
- **The 17.778 steps per degree** is carried over, not measured on this machine.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known
  to reach all three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or
  drive enforces a travel limit (the soft limits live only in this host). Racking (Y1 against Y2) is undetected. The vendor
  boards acknowledge nothing, so a Z height is a belief. No software stop is proven to reach the head board's Z lifts: the
  effect of 106r is unproven.

### Decisions for hamed (not taken here)
1. **The MOVE return code.** Confirm from the journal, before this ships, that an ordinary MOVE answers 0 on this ZMC.
2. **Jog, park and the bottom-camera move.** Should they go through the same checks (return code, arrival, stop gate)?
   The plan named only `/api/moveto`.
3. **A blow frame that did not leave.** Should it be a refusal, as the vacuum-off frame is, rather than a line in the
   route's answer?
4. **The blow belief after a STOP.** It needs the main thread to own it, or the pending record to carry it. Not changed here.
5. **The 17.778 steps per degree**, and the deadline's 1000 ms and factor of two, to be measured on the machine.
6. **The date.** This entry is dated 2026-10-21, the day of the work.

### Tests
- `scripts/test_motion_primitives.ps1` (new): 35 of 35 checks pass under pwsh 7.4.6 on Linux, failures 0 (the second review
  added four, below). They cover the
  trapezoid prediction; 200 random targets from an odd start, all landing exactly; rc 3 on X and on Y; a throw; a stall
  judged only after the prediction; a hang stopped at the deadline, with the boards' frames before RAPIDSTOP(2); NaN, the
  soft limits and the travel check; stop_pending and stop_halted with no MOVE sent; one value from the arrival check; and,
  added in the review, a STOP accepted while the profile is written (before the X MOVE, and before the Y MOVE after the X
  MOVE was sent), a STOP that forgets an awaited move, a ?DPOS that is not a whole number (refused, not read as 0), a
  zero-fraction ?DPOS (read as its whole number), an unreadable ?IDLE before and after the deadline, and the server's own
  tick reading an awaited move back (the tick is loaded from the server, with its other steps replaced by no-ops).
- `scripts/test_head_commands.ps1` (new): 67 golden cases generated from HEAD (`git archive HEAD`) by the test's own
  `-WriteGolden` mode, all 67 matched (one check; the second review regenerated the table from `git show HEAD:webui-server.ps1`
  and it matched again), and 27 checks of the new behaviour, the blow pair a STOP leaves open
  among them (28 checks in all with the golden check), all passed, failures 0. The two rows the review found could never be produced are gone.
  The golden set covers every route and argument listed in the plan, including an unfitted nozzle, disarmed, the head
  unreachable, and a ZMC that is not connected. Added in the review: a STOP that closes a blow between its registration and
  its opening frame (the closing frame is sent again after the opening one), an opening blow whose frame did not leave
  (belief not set open), a STOP refusing `Start-BlowPair`, `Move-NozzleR` and an open in `Send-VacuumFrame` (closes still
  go), and `Invoke-Stop` forgetting an awaited move.
- `scripts/test_board_send.ps1`: its loader takes the lamp and stop-gate functions. 27 checks pass.
- `scripts/test_event_log.ps1`: its loader takes the vacuum and gate functions. The count floor is unchanged at 5 (`-ge 5`).
  During this step the vacuum open's count moved into `Send-VacuumFrame`, which would have made the count 4, and the first
  version of this entry said so. Review put the count back where the command is asked for (`Set-NozzleVacuum` and the
  all-valves route), so the five count sites are as at HEAD and no check is weaker. Its metric-name checks are unchanged.
  161 checks pass.
- `scripts/test_supervision.ps1`: the route-gate check now counts a route as reaching a send when it calls one of the
  step-12 actuators, which send. The routes no longer send inline, so the old count of 12 was not reachable. The check
  still requires every gated route to reach a send. 112 checks pass.
- `scripts/test_calibration_file.ps1`: its loader takes the server's top-level functions, as `test_head_commands.ps1`
  does. Its Zmc-Exec stand-in answers `?DPOS` from the test's own state and `?IDLE` with -1, and sets the return code a
  MOVE is judged by. Its `Send-Refusal` takes the code. The test's armed and gantry flags are set, because the gates now
  read them. No check was removed or loosened. 114 checks pass.
- `scripts/test_journal_store.py`: the two version checks now expect classifier version 10, the version this step made.
  It exits 0 under python3 3.13 (271 checks), python3.8 and the cv4env Python 3.13. `scripts/test_journal_service.py`
  exits 0 under python3 3.13.
- `scripts/test_page_board_reports.mjs`: the refusal codes now include the `New-ActuatorRefusal "text" "code"` calls, and
  a check that `stop_pending` and `stop_halted` are among them.
- `scripts/run_ps_tests.ps1` (every PowerShell test and every page test, under the suite lock): exit 0, 22 passed and
  0 failed under pwsh 7.4.6 on Linux. The shared lock was held for more than 20 minutes by another process's
  `test_camera_v2.py` before this run started; this run was queued behind it.
- Not run: Windows PowerShell 5.1, where the server runs on the machine PC.

### Not yet
- `scripts/run_ps_tests.ps1` under Windows PowerShell 5.1 on the machine PC.
- A live MOVE on the machine, with a hand on the E-stop: the return code of an ordinary MOVE, the arrival read-back, and
  the deadline. Logged here before any claim about the machine.
- The jog, park and bottom-camera moves under the same checks (decision 2).

## 2026-10-21 (step 12, review) — the STOP gate is checked before each MOVE, a blow pair survives a STOP between its registration and its opening frame, and a whole-number read is accepted; the MOVE return code is still unverified (open for hamed)

**What changed.**
- **The STOP gate before each MOVE.** `Start-GantryMoveTo` checks `Get-StopRefusal` after each axis's profile writes and before
  its MOVE, not only at its entry. A STOP the second door accepts while those ZMC calls run is refused as `stop_pending` before
  the MOVE. A MOVE the ZMC already accepted is cancelled on both axes when a later check refuses. The review's probe had a STOP
  raised during `BASE(0)` followed by both MOVEs; that is now a refusal with no MOVE sent.
- **The blow pair.** `Start-BlowPair` refuses under a STOP before anything is registered. Its belief is set open only when its
  opening frame left. If the stop core closed the blow between the registration and the opening frame (it forgets a nozzle only
  once that nozzle's closing frame has left), the opening frame went out after the closing one. The closing frame is now sent
  again, and the nozzle is neither left registered nor believed open. The review's probe B had the blow open with nothing
  registered.
- **Gates inside the actuators.** `Move-NozzleR` refuses under a STOP on its own, as does the vacuum open in `Send-VacuumFrame`.
  `End-BlowPair` and a vacuum close are not gated: a close is never refused, and the stop core's closing frames depend on that.
- **A whole-number read.** `Read-ZmcInteger` accepts a whole number with a zero fraction (`-150000.0`), as the server's other
  position readers do. Any other text or fraction is refused, never rounded. Before this, a decimal answer refused every move
  with `ZMC not answering`. An unreadable `?DPOS` is still refused by name and never read as 0.
- **The vacuum count.** A vacuum open is counted where it is asked for, in `Set-NozzleVacuum` and in the all-valves route, as
  at HEAD. The first version of the step-12 entry moved it into `Send-VacuumFrame` and lowered `test_event_log`'s floor from 5
  to 4 to pass. Both are reversed: the floor is 5 again, and no check is weaker.
- **Corrections to the step-12 entry above**, which is not yet committed: the blow belief sentence (now with its exception),
  the STOP sentence (now with where the gate sits), the "Not changed" list (`/api/datum/home` and the lamp frame `10190q` are
  named, and no stop gate is said to apply), the deviation on the four routes, the MOVE precondition (the gantry-move path is
  not to be deployed until the journal is read), the STOP window, the test counts, and the event-log note.

**Residuals, as built (new or restated).**
- **The MOVE return code is still unverified.** Nothing in this step changes that, and the code was not changed to guess at
  what an ordinary MOVE answers. Until the journal is read, `/api/moveto` and every other caller of `Start-GantryMoveTo` is not
  to run on the machine. A nonzero or absent answer refuses the move and cancels both axes. That refusal is not proof that the
  axis stayed still: a MOVE that answered nonzero may already have moved it before the CANCEL, and the CANCEL's own answer is
  not read. If the answer is nonzero for ordinary MOVEs, the consequence is that every move is refused and the axis's position
  must be read back before the next command (a residual, listed in the second review below).
- **The STOP window is narrowed, not closed.** `Start-GantryMoveTo` now checks before each MOVE. A STOP accepted in the
  microseconds between the last check and the send is still followed by that MOVE, which runs until the stop core's
  RAPIDSTOP(2), sent by the main thread when it serves that STOP. The same applies to the routes outside this step (below).
- **Jog, park, the homing stop-position move and the bottom-camera move** are still inline, with no STOP gate, no return-code
  check and no arrival read-back (see the step-12 entry's residuals, and decision 2).
- **`$script:gantryLastOutcome` is read by the tests, not by the page.** The page sees a move that timed out through the SAFE
  STATE line, which it translates on a self-disarm (`webui/index.html`, `REFUSAL_FA`), and a move error through the journal
  (`gantry.move_error`). The arrived outcome is not shown anywhere.
- **The blow belief after a STOP** is unchanged: the stop core runs on the second door's thread, which does not own the valve
  beliefs. A nozzle that the second door closed can still read open until the next purge refreshes it.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known to
  reach all three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or drive
  enforces a travel limit (the soft limits live only in this host). Racking (Y1 against Y2) is undetected. The vendor boards
  acknowledge nothing, so a Z height is a belief. No software stop is proven to reach the head board's Z lifts: the effect of
  106r is unproven.

**Review findings not taken as written.**
- *Change the MOVE success test if ordinary MOVEs answer nonzero.* Not done: it cannot be verified offline, and a guessed success
  code would be a claim about the machine. The path is held back from the machine instead (above).
- *Route jog, park, datum/home and the bottom camera through the same gates.* Not done here. See decision 2 and the step-12
  deviations: the routes differ in ways a reroute would change, and hamed decides.
- *Gate `End-BlowPair`.* Not done: a close is never refused, and the blow pair a STOP left open depends on it.
- *Remove the `Gantry move did not arrive within` text from `REFUSAL_FA`.* Not done: the page translates a machine's `last` line
  on a self-disarm, and a STOP's `SAFE STATE` line is that line.
- *Remove `$script:gantryLastOutcome`, or show it in the status.* Not done: the tests read it. The page does not need it (above).

**Decisions for hamed (not taken here).**
1. The MOVE return code, as before: confirm from the journal's `zmc.execute_error` rows that an ordinary MOVE answers 0.
2. Jog, park, datum/home and the bottom-camera move: whether to route them through the STOP gate, the return-code check and the
   arrival read-back. The one-line STOP gate could be added to each MOVE now; the rest needs the routes' own behaviour decided.

### Tests
- `scripts/test_motion_primitives.ps1`: 35 of 35 checks pass under pwsh 7.4.6 on Linux, failures 0. Nine checks were added in
  this review: a STOP accepted during the profile's writes (twice), a STOP that forgets an awaited move, a ?DPOS that is not a
  whole number, a zero-fraction ?DPOS, an unreadable ?IDLE before and after the deadline, and the server's own tick. Four more
  were added in the second review (below).
- `scripts/test_head_commands.ps1`: 28 checks in all, failures 0. The golden check still matches all 67 HEAD cases. Six
  checks were added: the blow race, the blow belief, the gate in `Start-BlowPair`, the gate in `Move-NozzleR`, the gate in the
  vacuum open, and `Invoke-Stop` forgetting an awaited move. Two golden rows that could never be produced were removed. Four
  more were added in the second review (below).
- `scripts/test_event_log.ps1`: 161 checks pass with the floor restored to 5.
- `scripts/test_motion_primitives.ps1` loads every top-level function, so the server's own `Invoke-MachineTick` is tested there
  with its other steps replaced by no-ops. `scripts/test_main_loop_tick.ps1` runs a stand-in tick and does not test the server's.
- **Mutation check.** 19 mutants were run against `webui-server.ps1` (copies, one change each) and the named test file was run on
  each. 18 were killed: G, J, Q, S, V, X, Y, AM, AN, AO, AX, AU, AP, AQ, AR, AS, AT and AV. Mutant H (an unreadable ?DPOS read as 0)
  survived, but it changed only the final `return $null` of `Read-ZmcInteger`, which a non-numeric answer never reaches (it returns
  early). H was replaced by H2, which returns `[long]0` at that early return, and H2 is killed by test (12). The mutants are
  scratch files outside the repo and are not kept.

## 2026-10-21 (step 12, second review) — a STOP forgets the awaited move first and refuses a vacuum open as a STOP, not a link fault; the MOVE return code is still unverified, and the evidence for it is weaker than the first review said (open for hamed)

**What changed.**
- **The awaited move is forgotten first.** `Invoke-Stop` clears `$script:gantryTarget` at its top, before any stage that could
  throw. The first review had it at stage 3, after `Set-StopHalts`, which is not inside a `try`. A throw there left the awaited
  move in place, and a later tick could judge that move against a machine a STOP had already halted. Test (19) covers it, and
  the head test covers the route `/api/moveto`.
- **A STOP that overtakes a vacuum open is reported as a STOP.** `Send-VacuumFrame` refuses an open under a STOP. Before this
  change, `Set-NozzleVacuum` answered that refusal with "Head board command not delivered" (`head_link`). When the gate reports
  a STOP, it now returns the STOP refusal (`stop_pending` or `stop_halted`), and no frame is sent. `docs/JOURNAL.md`'s step-12
  section says so. A vacuum close is still never refused.
- **Both lamps stop at the upper frame.** `Set-Lamp` returns on a refused upper frame before the lower frame is sent, and neither
  lamp's state changes. The order was already this way; it is now tested, not assumed.
- **Test (17) checks the formula it names.** It compares the deadline with 1000 ms + 2 × the prediction, using the target as it
  was recorded. The first version read the target after the stop had cleared it, so the formula failed in the full suite. The
  standalone run that had passed was on an earlier edit of the test. The test keeps a reference to the target before the stop.
  No check was removed. The test is new in step 12.

**Residuals (new or restated).**
- **The deadline is judged at main-loop passes, not in real time.** `Invoke-GantryArrivalCheck` runs from `Invoke-MachineTick`,
  which runs once per pass of the request loop, about every 50 ms while the server is idle (`$script:requestWaitMs`). While a
  request is being served, no pass runs. A move that passes its deadline during a long request is judged when that request
  returns, and until then the controller keeps moving. A STOP is not affected: the second stop door serves it.
- **⚠ The MOVE return code is still unverified, and the evidence for it is weaker than the first review said.** The server reads
  the controller's answer from `ZMC_Execute` (the `ZmcHardware` declaration in `webui-server.ps1`). Commit `b23fc98`, on
  `origin/claude/zmc-delta-driver-dry-run-xwmmz9` and not in the history of `cycle-build`, has two things that bear on it, and
  neither settles it:
  - its error table maps `0` to "ok". That table is transcribed from a third-party repository (`lejoyke/ZMotionSDK`,
    `src/ZMotionSDK/ErrorCode.cs`), not from a vendor document, as the table's own comment says;
  - its `docs/zmc-ffi.md` says a non-zero return from `ZMC_DirectCommand` means "the command may or may not have run". That is a
    different call from `ZMC_Execute`, and the document does not describe what `ZMC_Execute` returns.
  The journal's `zmc.execute_error` rows would show what an ordinary MOVE answers on the machine. They live on the machine PC and
  were not readable from here. Until they are read, `/api/moveto` and every other caller of `Start-GantryMoveTo` is not to run on
  the machine. A nonzero or absent answer refuses the move and cancels both axes, and the CANCEL's answer is not read. So if
  ordinary MOVEs answer nonzero, every move is refused, but a refused MOVE may already have moved its axis before the CANCEL
  reached it. The axis's position must then be read back before the next command; nothing in this step reads it back.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known to
  reach all three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or drive
  enforces a travel limit; the soft limits live only in this host. Racking (Y1 against Y2) is undetected. The vendor boards
  acknowledge nothing, so a Z height is a belief. No software stop is proven to reach the head board's Z lifts: the effect of
  106r is unproven.

**Decisions for hamed (not taken here).**
1. The MOVE return code. Read the machine journal's `zmc.execute_error` rows: does an ordinary MOVE through `ZMC_Execute` answer
   0? If it answers anything else, the MOVE check is wrong and must change before any gantry move runs on the machine. The
   check is not changed here, because a guessed success code would be a claim about the machine.
2. Jog, park, datum/home and the bottom-camera move, as in the first review: whether they go through the STOP gate, the
   return-code check and the arrival read-back. They are unchanged.
3. Whether the arrival deadline should be judged on a timer of its own, not once per pass of the request loop (the first
   residual above). Not changed here.

### Tests
- `scripts/test_motion_primitives.ps1`: 35 of 35 checks pass under pwsh 7.4.6 on Linux, failures 0. This review added four:
  (12) a `?DPOS` of `1001.5` is refused by name, (16) `Zmc-Exec` keeps the command, return code and duration of its last call,
  (17) the deadline is exact (the formula check above), and (19) `Invoke-Stop` forgets an awaited move before its first stage.
- `scripts/test_head_commands.ps1`: 28 checks, failures 0, the golden check included. This review added four: a vacuum OPEN whose
  STOP is accepted after the gate is refused as `stop_pending` with nothing sent; a vacuum CLOSE is sent whatever the STOP state;
  both lamps with the upper frame not sent (the lower frame is not sent and neither lamp changes); and the static check that the
  stop door's table holds the blow table by reference (`blowOpen = $script:blowOpen`).
- Full suite: `scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`, 22 passed, 0 failed, exit 0 (pwsh 7.4.6 on
  Linux). The first run of this review failed on test (17); the cause is above, and the rerun passed.
- `scripts/test_journal_store.py` and `scripts/test_journal_service.py`: exit 0 under python3 3.13.
- **Mutation check on the final code.** 18 mutants of `webui-server.ps1` (scratch copies, one change each, from `s12/mutate.py`),
  each run through the test that names it. 18 killed, 0 survived. The run was made after the test fix above. It replaces the
  letter-coded run in the first review entry, which was made before that fix.
- Not run: Windows PowerShell 5.1 on the machine PC, and any live MOVE on the machine (with a hand on the E-stop).

## 2026-10-21 (step 12, third review) — a refused BASE writes no parameter, a move checks its profile, its Y BASE and a STOP before each MOVE, and motion is refused while a move is awaited or after an off-target arrival; the MOVE return code is still unverified (open for hamed)

**What changed.**
- **A refused BASE writes no parameter.** `Set-AxisParams` sent SPEED, ACCEL, DECEL, FASTDEC and SRAMP after a refused
  `BASE(n)`, so they landed on whichever axis BASE had been left on. Now the first refusal is kept (`Note-ZmcWrite`) and no
  parameter is written after it. A call with no return code counts as refused.
- **A gantry move checks its profile before its first MOVE.** `Start-GantryMoveTo` writes the Y profile and then the X profile
  through `Set-GantryProfileChecked`. A refused write returns "The X|Y profile was not written ... No MOVE was sent, and no target
  was recorded." Before this review the Y profile was written after the X MOVE, with its writes unchecked.
- **The Y MOVE follows a checked BASE and a STOP gate.** `Set-GantryBaseChecked 1` runs between the two MOVEs. A refusal cancels
  both axes and returns "The Y MOVE was not sent: ...". A STOP accepted after the X MOVE is checked before the Y MOVE, and it
  cancels both axes. The target is recorded only after both MOVEs are accepted.
- **A move the read-back still awaits refuses the next motion.** `Get-GantryReadyProblem` refuses while `$script:gantryTarget`
  is set ("A gantry move is still being checked"). A pending or halted STOP is named first. Before this, an axis that reads idle
  before its move has begun could be moved over the awaited one.
- **Motion is refused after an off-target arrival until the datum is set again.** `Test-GantryArrived` sets
  `$script:gantryOffTarget`. `Get-GantryOffTargetRefusal` refuses `/api/moveto` (through `Start-GantryMoveTo`), jog, park and the
  bottom-camera move. `Set-Datum` lifts it. Nothing is stopped; see decision 2.
- **The purge says when a STOP refused its blow.** `Invoke-PurgePulse` returns "Purge on nozzle N was refused, and no blow was
  sent: ..." when a STOP refused the blow's opening, and makes no second wait for a blow it did not send.
- **The page says what is not known.** A refused MOVE had been shown as "nothing moved". Nothing established that: the answer to
  CANCEL is not read. `webui/index.html`'s REFUSAL_FA now says the axis may have moved, and adds full sentences for the profile,
  Y MOVE, awaited, off-target and purge refusals.
- **Earlier wording corrected.** This step's main entry described `/api/moveto` as running its checks before the controller
  sync; the route syncs first, as at HEAD. The MOVE residual in the first and second reviews was corrected: a refused MOVE may
  already have moved its axis, and the CANCEL that follows is not read.
- **The journal classifies the new texts.** `journal_store.py`: `zmc_refused` takes the profile and Y MOVE refusals; `zmc_down`
  takes them when the reason is "ZMC not answering"; `gantry_state` takes the awaited and off-target texts. `CLASSIFIER_VERSION`
  stays 10: this uncommitted step introduces it (HEAD is 9).
- **Three test harness fixes, no check removed or weakened.** (a) `test_homing_sim.ps1`'s `Zmc-Exec` stub never set
  `$script:zmcLastRc`, so every BASE read as refused and the homing axes received no parameters. The stub now sets 0 for an
  accepted command, and null once the link has gone, as "nothing answers". (b) In `test_calibration_file.ps1`, each `moveto` case
  after the first starts with `$script:gantryTarget = $null`. The first move is awaited, and its arrival read-back (run by the
  main loop, which these tests do not run) never clears it. The awaited refusal has its own tests in the head and motion suites.
  (c) `test_journal_store.py` gains five samples: the awaited and off-target texts, the profile and Y MOVE refusals, and a
  `zmc_down` profile text.

**Residuals (new or restated).**
- **⚠ The MOVE return code is still unverified.** A non-zero or absent answer to a MOVE refuses it and cancels both axes, and the
  CANCEL's answer is not read. Nothing on the machine has yet shown what an ordinary MOVE answers through `ZMC_Execute`.
  `/api/moveto` and every other caller of `Start-GantryMoveTo` must not run on the machine until the journal's
  `zmc.execute_error` rows for `MOVE(` are read.
- **⚠ A refused MOVE may already have moved its axis, and nothing reads the axis back.** After a refused MOVE no target is
  recorded, nothing awaits the move and no off-target flag is raised. The position is then not confirmed by any read until a
  later check happens to make one. The same holds after a refused Y MOVE that follows an accepted X MOVE.
- **A profile written before a refused write stays on the controller.** Only the refused write is reported. The next move writes
  its own profile again.
- **`Enable-Drives` and the homing cycle ignore refused writes, as at HEAD.** Their configuration writes do not check return
  codes. Not changed here.
- **An off-target arrival stops nothing.** The machine stays armed, and motion is refused until the datum is set again. Reset
  (the homing cycle), `/api/datum/home` and `/api/datum/from-mark` are not gated by that refusal, since they set the datum again.
- **Jog, park, datum/home and the bottom-camera move have no STOP gate, return-code check or arrival read-back of their own**,
  apart from the off-target refusal above. This is the reviewer's list, carried forward.
- **The arrival deadline is judged once per main-loop pass**, as in the second review. Unchanged.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known to
  reach all three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or drive
  enforces a travel limit; the soft limits live only in this host. Racking (Y1 against Y2) is undetected. The vendor boards
  acknowledge nothing, so a Z height is a belief. The effect of 106r on a Z lift is unproven.

**Decisions for hamed (not taken here).**
1. The MOVE return code, as in the second review. Read the machine's `zmc.execute_error` rows for `MOVE(` before any move runs
   on the machine.
2. An off-target arrival: keep it as a motion refusal only, or also stop the machine? And should Reset (homing) be refused while
   the off-target flag is set? As built it is not, because Reset is how the datum is set again.
3. After a refused MOVE, read the axis back before the next command. Not built here.
4. Jog, park, datum/home and the bottom-camera move: the STOP gate, the return-code check and the arrival read-back. Still open.
5. `Enable-Drives` and the homing cycle: whether a refused configuration write should stop the sequence. Not changed here.

### Tests
- `scripts/test_motion_primitives.ps1`: 52 PASS lines, failures 0, under pwsh 7.4.6 on Linux. This review adds (20) to (27): a refused
  BASE(0) with no parameter write; BASE(0) throwing; FASTDEC on Y and DECEL on X refused by name; BASE(1) refused between the two
  MOVEs, cancelling both axes; soft-limit boundaries (one past refused, the limits accepted and landing exactly); the prediction
  for unequal ramps; an awaited move refusing a second move; an off-target move refused until `Set-Datum`. Test (10c) adds a STOP
  at the first BASE(2): no MOVE and no CANCEL.
- `scripts/test_head_commands.ps1`: 45 PASS lines, failures 0, the golden check included (67 of 67 HEAD cases). This review adds
  `/api/moveto` refused one past each soft limit (X 661, X 19 Y 200, X 300 Y 501, X 300 Y 19) and accepted at the limits (X 660,
  X 20); a move with no datum refused before any sync, as at HEAD; an awaited move and an awaited jog refused; an awaited move with
  a STOP pending named as the STOP; an off-target jog and move refused; the purge at 301 ms refused and 300 ms accepted; and a STOP
  in the purge's gap, or pending there, refusing the blow with one slice and no blow frame.
- `scripts/test_calibration_file.ps1`: ALL PASS, 115 PASS lines, after harness fix (b). It failed before that fix, because the
  awaited refusal stopped the second `moveto` case.
- `scripts/test_homing_sim.ps1`: 40 PASS lines, failures 0, after harness fix (a). It failed before that fix.
- Full suite `scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`: 22 passed, 0 failed, 0 not run, exit 0 (pwsh
  7.4.6 on Linux). The first run of this review failed on the two suites in (a) and (b); their cause is above, and the rerun
  passed. The page tests `test_page_board_reports.mjs` and `test_page_stop.mjs` pass in that run.
- `scripts/test_journal_store.py` (271 PASS lines) and `scripts/test_journal_service.py` pass under python3 3.13, under the OpenCV
  4.10 environment's 3.13 interpreter, and under python3.8 (3.8.20). `test_camera_v2.py` and `test_vision_core.py` pass under
  python3 3.13 and the OpenCV 4.10 environment. Under 3.8.20 here they fail at import (no `cv2` module): an environment gap, not a
  result.
- **Mutation check on the code this review added.** 9 mutants of `webui-server.ps1` (scratch copies, one change each, from
  `s12/mutate3.py`): the parameter skip after a refused BASE, the null-return-code rule, the Y BASE check, the STOP gate before the
  Y MOVE, the profile refusal, the awaited gate, the off-target gate and its recording, and the purge's refused open. 9 killed,
  0 survived.
- Not run: Windows PowerShell 5.1 on the machine PC, and any live MOVE on the machine (with a hand on the E-stop).

## 2026-10-21 (step 13) — Z is a labelled belief: a nozzle counts as down while it is commanded below clear, inside its busy window, or held by an unconfirmed move; a Z move waits for a STOP to be carried out and for ARM, a Z DOWN also waits for the gantry and the feeders; the feeders, conveyor, clamp and rail wait while a nozzle is down; the 2 mm allowance is a total; a timing measurement exists. The timing model is assumed and Z stays open loop (open for hamed)

**What changed.**
- **Z is a labelled belief.** `Set-NozzleZBelief` records each Z move in `z_state`: the commanded steps, the time it was sent, `busy_until_ms = now + base_ms + ms_per_mm × |mm|` (`$zTimingCfg`: base 300 ms, 100 ms/mm, `source 'assumed'`, `window_ms` 3000, `margin_ms` 1000), the steps it started from, whether its frame left this PC, and its unconfirmed hold (below). Nothing has measured these figures. `/api/status` carries `z_belief` (`Get-ZBeliefStatus`): the server's label `Z: timed belief (assumed)`, which the page shows in Persian with this English in its title; each nozzle's commanded height, busy time left, believed-down flag, whether its last frame left, and whether it is held; and the gantry travel since a nozzle went down.
- **A nozzle is believed down** while its commanded height is above `z_travel_clear_mm`, or while an unconfirmed move holds it, or inside the busy window of a move that started below clear (`Test-NozzleBelievedDown`). A move whose start is unknown counts as having started below clear.
- **An unconfirmed move holds the nozzle.** A move whose frame did not leave this PC holds the nozzle at the height it was at before that move (`unconfirmed`, `held_from_steps`). The hold is not a time window. Only the operator's zero (`/api/head/z-zero-here`) or a head reset that homes the nozzle (`Invoke-HeadInit`) supersedes it. A later move that leaves this PC does not lift it: the earliest unconfirmed height is kept. The unconfirmed move's busy window is kept too, so a zero at once after it does not shorten it.
- **The 2 mm allowance is a total since a nozzle went below clear.** `gantry_travel_since_clear_mm` adds the length of each gantry move made while a nozzle is down: every move through `Start-GantryMoveTo`, the jog (`/api/jog`, its own distance), the park route and the bottom-camera route. The length is the straight-line (Euclidean) distance between the move's two ends, a lower bound on the path (see residuals). The total starts again when every nozzle is believed up.
- **A Z move waits for a STOP to be carried out, and for ARM.** `Get-NozzleZMoveRefusal` runs `Get-StopRefusal` first, in both directions: `stop_pending` while a STOP the second door accepted has not been carried out, and `stop_halted` while the machine is halted until ARM. It is checked in `Move-NozzleZ` (so the bottom-camera route and the measurement's strokes have it too), in `/api/head/z` and in `/api/head/z-to`. A Z UP is refused under a STOP as well (decision 8).
- **A Z DOWN waits for the gantry and for the feeders.** `Get-NozzleZDownRefusal`: `z_down_no_gantry_state` when the ZMC is not connected, `z_down_gantry_moving` while `Test-AxesIdle` is false, and `z_down_feeder_stroke` while the feeder queue holds frames, read under its lock. A Z UP is never refused by these two rules. The feeder worker takes a frame off the queue and sends it under the same lock, so the count is exact about what is still to go; the gate ends when a stroke's last frame has left this PC.
- **The feeders, the conveyor, the clamp and the rail wait while a nozzle is down.** `Get-NozzleDownBoardRefusal` (code `nozzle_down_board`) runs in `/api/feeder/advance`, `/api/conveyor`, `/api/clamp` and `/api/rail`. It names each nozzle believed down with its reason, and says nothing was sent. The moves through `Start-GantryMoveTo` (`/api/moveto`, `/api/park`) are refused by the travel check, which names the nozzle the same way, with no code.
- **A timing measurement.** `GET /api/head/z-timing?nozzle=N&mm=D` (`Get-ZTimingRefusal`, `Invoke-ZTimingStroke`, `Invoke-ZTimingMeasure`): one stroke down to depth D, one back up to the height the nozzle had. Each stroke has its own window, the longer of `window_ms` and its predicted time plus `margin_ms` (the predicted time, `base_ms + ms_per_mm × mm`, is longer than 3000 ms from 27 mm). For each stroke it collects the head board's reports after the command and says whether the first `z,<pulses>,s` has the commanded SIZE. The sign is reported as sent and not compared, because its convention is not in this repository. It changes no model value: `head.z_timing` records `changed_model: false` and `sign_checked: false`. Refusals, each with a code: nozzle not fitted or not homed; depth outside 0 to `z_max_down_mm`, or not below the nozzle's height now; UDP 6666 not heard; a STOP pending or halted; the gantry moving or unreadable. A STOP served during the down stroke, or a STOP refusing the up stroke, ends the measurement with no up stroke, and the answer is the state. Any other refusal of the up stroke says the nozzle was left at depth.
- **The page.** Card `zTimingCard`: the belief box, a nozzle select, a depth field and the button «اندازه‌گیری زمان Z», a `data-motion` control. `REFUSAL_CODE_FA` carries the ten step-13 codes (`z_down_feeder_stroke` included), and `REFUSAL_FA` carries text fallbacks for answers with no code. The card says Z stays open loop and that the heights are what this server commanded.
- **The journal.** `journal_store.py`: `CLASSIFIER_VERSION` is 11 (it was 10 at step 12). New event kind `head.z_timing`; causes `z_timing` (a refused or half-way measurement) and `z_down_wait` (a Z DOWN waiting for a feeder stroke). `gantry_state` and `nozzle_down` (which takes the board gate's text) take the step-13 texts. `docs/JOURNAL.md` has the tables.

**Found in review, and fixed.** (review of this step, 2026-10-21)
1. Blocking: an unsent Z UP left the nozzle believed up once its busy window ended, so a gantry move could go through with the nozzle still at its height. Fixed by the unconfirmed hold. A second look found the first fix was undone by any later sent move, which replaced the record: an unsent Z UP from 33 mm and then a sent 1 mm Z DOWN read as 1 mm. Fixed: a later sent move keeps the earliest unconfirmed height (`held_from_steps`).
2. Blocking: no STOP gate on Z moves. Fixed: `Get-NozzleZMoveRefusal` (STOP first, in both directions, then the Z-DOWN gate) in `Move-NozzleZ`, `/api/head/z`, `/api/head/z-to` and the measurement's strokes.
3. Should-fix: the fixed 3000 ms window was shorter than the predicted move for depths over 27 mm (300 + 100 × mm > 3000), so an up stroke could start while the down move was still believed busy. Fixed: window = max(3000, predicted + 1000 ms), per stroke.
4. Should-fix: the head's report sign was compared, though its convention is not in this repository. Fixed: the size is compared; the sign is reported and not checked, and the summary and the page say so.
5. Should-fix: a Z DOWN was not refused while a feeder stroke's frames were still queued, although the planner's overlap rule (`smt-planner/src/overlap.rs`) is symmetric. Fixed: `z_down_feeder_stroke`.
6. Should-fix: the travel count used max(|dx|, |dy|), which counts a 2 mm diagonal (2.83 mm of straight line) as 2 mm. Fixed: the Euclidean length (decision 4 of the first draft, taken in review). The comment on `Get-GantryMoveLengthMm` said the carriage travels that line; the code issues separate X and Y MOVEs, so the comment now says the length is a lower bound.
7. Should-fix: a STOP that refused the measurement's up stroke was reported as a stroke stopped half-way. Fixed: a STOP code ends the measurement as stopped; any other refusal says the nozzle was left at depth.
8. Should-fix: the page showed the belief label, the stroke texts and the held reason in English. Fixed: Persian, keyed by code, with the server's text kept in a title or in brackets.
9. Nits: the route's `$zmm` spacing restored; the step-12 "covers every move" sentence is scoped below rather than rewritten.
10. Harness: a feeder halt left by an earlier STOP case refused Z moves in a later `test_homing_sim` case; it is cleared there as Invoke-Arm clears it. `test_event_log` lists `Set-NozzleZBeliefSuperseded` and the STOP-gate functions.

**Deviations from the plan.**
1. The Z DOWN gate also sits on `/api/head/z` and `/api/head/z-to`, so the refusal carries its code before the move is sent. The plan named Move-NozzleZ alone; Move-NozzleZ refuses too.
2. A Z DOWN is refused when the ZMC is not connected (`z_down_no_gantry_state`), because `Test-AxesIdle` cannot read the gantry with no ZMC.
3. The measurement's depth must reach below the nozzle's height now (`z_timing_depth`, second text). The plan gave only "mm ≤ z_max_down_mm".
4. A STOP during a measurement ends it with no up stroke, and the answer is the state, as the park and the bottom-camera routes answer a STOP. The plan does not say what a STOP does to a measurement.
5. A Z UP is refused under a STOP and under `stop_halted`. The plan gave the gantry and feeder rules only; this is a decision (decision 8).
6. The travel total lives in `$machineState`, so `/api/status` and the page read it with the other belief fields.

**⚠ Residuals as built.**
- **⚠ Z stays open loop, and the heights are commanded, not measured.** The head board reports no height. A stalled or lost lift is still recorded as moved, and in timed mode nothing detects it. The measurement shows what the board says about each stroke, not where the lift is.
- **⚠ The timing model is assumed.** Base 300 ms and 100 ms/mm are not measured. The busy windows, and so the protection the travel total gives, are only as good as those figures. The label reads `timed belief (assumed)` until a measured model exists (hamed; cycle.json, step 15).
- **⚠ The measurement lowers a nozzle on the machine, wherever the gantry stands.** It is refused while the gantry moves, but nothing checks what lies under the nozzle: a feeder, the board or the rail. The depth can be up to `z_max_down_mm` (42 mm). Run it with the nozzle over clear ground and a hand on the E-stop. The E-stop is single-channel and needs a person.
- **⚠ A STOP during the down stroke leaves the nozzle down.** The measurement ends with no up stroke, and nothing raises the nozzle. The belief keeps it down, so the feeders, conveyor, clamp and rail stay refused. A Z UP is refused under `stop_halted` until ARM, so the nozzle is raised by a person after the machine is armed again (decision 7).
- **⚠ A nozzle of unknown height is believed up, unless an unconfirmed move holds it.** A nozzle not homed, or one that did not reach its home sensor at the last head reset, is believed up by the travel check, as before this step. An unconfirmed move from an unknown height holds it down until the operator's zero or a home. Open decision 2.
- **⚠ A Z frame that did not leave this PC still moves the recorded height.** Pre-existing (step 8, review 3). The hold makes an unsent Z UP count as down, which errs towards refusing; an unsent Z DOWN is recorded as down. Open decision 6.
- **⚠ The travel count is a lower bound on the path.** X and Y are commanded by separate single-axis MOVEs on their own profiles, and the ZMC is not asked to interpolate them, so the nozzle can travel further than the straight line the count uses. A 2 mm by 2 mm move is counted as 2.83 mm, and its path may be longer. Decision 4.
- **⚠ The feeder gate ends when a stroke's last frame has left this PC, not when the feeder has finished moving.** No completion is reported for a feeder stroke. No duration is invented.
- **⚠ The conveyor, the clamp and the rail are not seen by the Z-DOWN gate while they move.** `nozzle_down_board` checks the belief when the command is sent. No completion is reported for them. Decision 11.
- **⚠ Pump ON, the conveyor, the clamp, the rail and feeder advance are not refused by the STOP gate while a STOP is pending.** Those routes check ARM (`Test-Armed`), and for the feeders the halt inside `Add-FeederStroke`. A carried-out STOP disarms the machine, so they are refused from then on. Between the second door accepting a STOP and the main thread carrying it out, they are not refused. Pump ON is not in step 12's list of gated outputs either. Not changed in this step: adding `Get-StopRefusal` to those routes is a behaviour change (decision 13).
- **⚠ `Test-AxesIdle` reads axes 0 and 1 only.** Axis 2 (Y2) is not read, because while it follows axis 1 its CONNECT is itself a running move. A Y2 move on its own is not seen by the Z-DOWN gate. Decision 12.
- **⚠ A head report that arrives after its own stroke's window is taken by the next stroke,** if it arrives after that next stroke's command. The test documents this as a limit. Decision 5.
- **Step 12's "covers every move" is scoped here, not rewritten.** It covered the ZMC gantry moves through `Start-GantryMoveTo`, valve ON, rotation, the purge and lamp ON. It did not cover Z lifts, which step 13 now gates. It did not cover the conveyor, clamp, rail or pump either (the residual above).
- **Jog (`/api/jog`) sends its MOVE without a return-code check,** as at step 12. Step 13 did not change it.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person. There is no external device monitoring (EDM) and no guard interlock. No controller or drive enforces a travel limit. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing, so a Z height is a belief. The effect of 106r on a Z lift is unproven.

**Decisions for hamed (not taken here).**
1. The timing model: keep 300 ms and 100 ms/mm as the belief until a measured figure exists, and where that figure is kept (cycle.json, step 15).
2. A nozzle of unknown height: believed up as built unless an unconfirmed move holds it; or believed down until homed.
3. Whether the measurement may run over a feeder or the board: a position check before the stroke, or an operator rule.
4. The travel measure: the straight line (as built, taken in review), or a path length (|dx| + |dy|), which is the stricter bound for separate X and Y MOVEs.
5. The late-report rule: a report after its window is dropped, not counted against the next stroke.
6. Whether `z_heights` should stay unchanged when a Z frame did not leave (step 8, review 3, still open).
7. After a STOP during the down stroke: raise the nozzle automatically, or leave it to a person after ARM (as built).
8. A Z UP refused under a STOP and under `stop_halted` (as built; taken in review, not in the plan): a raise after a STOP waits for ARM. Confirm, or allow a raise under a STOP.
9. A sent move does not lift an unconfirmed hold; only the operator's zero or a home does (as built, conservative). Confirm, or give the belief a physical check.
10. The feeder gate ends when the last frame has left this PC (as built). The alternative is a completion report that the boards do not send.
11. The conveyor, clamp and rail while a Z DOWN waits: a completion report, a timed model (none exists), or refusing them while a Z move is pending.
12. Axis 2 in `Test-AxesIdle`: read Y2 when it is not following axis 1 (as built: not read).
13. Pump ON, conveyor, clamp, rail and feeder advance under a STOP that is pending: add `Get-StopRefusal` to those routes (not done here; a behaviour change). Found in this review, not by a reviewer.

### Tests
- `scripts/test_interlocks.ps1` (new, table-driven, simulated head): 93 PASS, 0 failures. It runs the server's real route bodies (taken from `webui-server.ps1` by AST), a simulated head board that answers each Z frame after a set delay on a simulated clock, a simulated ZMC, and the fa-IR culture. It covers the STOP gate in both directions on the Z routes and the measurement, the Z-DOWN gate (gantry, no ZMC, feeder queue), the unconfirmed hold (not lifted by a sent move, lifted by the zero), the cumulative allowance, the busy windows, the board gates, the measurement's refusals and its timing (within 5 ms of the simulated delay), a head that reports the opposite sign, the Euclidean length, and the page-side codes and label. `Test-StopRequested` is stubbed so a STOP can be served at a simulated time; the server's own STOP path is covered by `test_head_commands.ps1` and the stop tests.
- `scripts/test_page_z_timing.mjs` (new): 39 PASS, 0 failures. It runs the page's inline script in a vm: the belief card (Persian label with the English in its title, rows, the held reason, escaping), the nozzle select, the measurement's request and timeline, the ten step-13 codes, the text-only fallbacks, and the toasts.
- `scripts/test_page_board_reports.mjs`: 57 PASS. `scripts/test_page_stop.mjs`: 64 PASS.
- `scripts/test_journal_store.py`: 272 PASS lines under python3.8 (3.8.20), python3 (3.13.16) and the cv4env interpreter. `scripts/test_journal_service.py`: 166 PASS lines under the same three. The `CLASSIFIER_VERSION` pins are 11.
- PowerShell suites, on pwsh 7.4.6 under Linux: `test_event_log.ps1` 161 PASS; `test_head_commands.ps1` 44; `test_motion_primitives.ps1` 51; `test_homing_sim.ps1` 39; `test_calibration_file.ps1` 114; `test_board_send.ps1` 27; `test_feeder_stop.ps1` 21; `test_board_reports.ps1` 107.
- Full suite `scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`, pwsh 7.4.6 under Linux, one run: 24 passed,
  0 failed, 0 not run (215 s). The runner covers the PowerShell and page tests; the Python suites above are run separately.

**Not yet.**
- Nothing has been run on the machine. The suites use simulators, stubs and loopback.
- Windows PowerShell 5.1 has not been run; the suites ran under pwsh 7.4.6 on Linux.
- The measurement has not been run against a lift on the machine, so the head board's answer to a timed stroke is unobserved, and its sign convention is unknown.
- The timing model waits on hamed's measurement and on cycle.json (step 15).
- Jog, and the datum and home routes: return-code checks and arrival read-back, as in step 12.

## 2026-10-21 (step 15) — feeder positions, pick and place depths, the board surface, tips, packages and the reject station are data the server owns in feeders.json and cycle.json; every depth is commanded, not measured, and the Z timing model can be set from an operator's figure, live (open for hamed)

**What changed.**
- **Two files the server owns.** `feeders.json` (80 feeder records) and `cycle.json` (Z timing, tips, board touch points, packages, the
  reject station, the cycle settings) are written only by the `/api/feeder/*` and `/api/cycle/*` routes. Both are gitignored. A file
  that is unreadable, a version this server does not read, or missing while a `.bak` or a temporary copy is beside it, is refused and
  never replaced (`Read-DataFile`). Every field is checked before a write; a write is atomic and keeps the previous file as `.bak`.
  The schema, the routes and the refusal codes are in `docs/CYCLE-DATA.md`.
- **Feeders.** `/api/feeder/teach` records the feeder's position from the ZMC now (`?DPOS`), with the datum it was taught under. It
  goes through the Test-GantryReady rule (`Get-GantryReadyProblem`: ARM, the ZMC, the gantry enabled, a datum, a `corner_manual` datum
  refused while switch homing is available, the axes idle, no unjudged move) and the soft limits. `/api/feeder/depth` records a
  pick depth from the nozzle's commanded depth, referred to the reference nozzle through its tip delta. It needs no ARM and moves
  nothing, but it is gated: the feeder must be taught; the gantry must be settled and not off target; the nozzle must be over the
  pocket within 1.0 mm **by the server's belief** of its place (the gantry counter plus the calibration's top link and offset); the
  head must not have restarted; the nozzle must not be in, or holding, a Z move; its height must be known, below home and within
  `z_max_down_mm`; and it must have a tip delta. With no calibration that gives the nozzle's place, no depth is recorded. `/api/feeder/set` sets the pocket angle, interval (10..500 ms, legacy default 50), settle, kind, advance and enabled.
  `/api/feeder/visit` moves the top camera over a taught pocket through `Start-GantryMoveTo`, with its gates and the step-13 travel
  allowance. It is the only motion in this step.
- **The board surface.** `/api/cycle/board-touch` records a touch point: the nozzle's place (G + top_link + offset, from
  `nozzle-calibration.json`), its commanded depth, the datum and whether the offset is measured. The surface is a least-squares plane
  through the points, each referred with its nozzle's tip delta; a target is inside the touched area when it is within 3 mm of their
  convex hull. `/api/cycle/board-clear` removes the points and keeps everything else.
- **Tips.** `/api/cycle/tip` sets nozzle n's delta from C6's bottom focus (both nozzles calibrated, converted from steps to mm with
  `z_pulses_per_mm`) or from a touch pair (the same spot within 1 mm). The reference nozzle is zero.
- **Packages and the reject station.** Five nominal thicknesses (0201 0.23, 0402 0.35, 0603 0.45, 0805 0.6, 1206 0.6 mm) until a
  measured one is set. `/api/cycle/reject/set-here` records the reject station at the gantry's point under the same gates as a teach;
  `/api/cycle/reject/drop-depth` sets its drop depth, up to `z_max_down_mm`.
- **The Z timing model.** `/api/cycle/z-timing/set` writes `base_ms` and `ms_per_mm` as `source: measured` and changes the model that
  Move-NozzleZ's busy windows use from the next Z move on. The figures are the operator's; this server measured nothing here.
- **Cycle settings.** `/api/cycle/set` sets the blow time, the pick and place dwells, the hover, the placement press, the pick bite and
  the console flag. **Blow cannot be switched on**: `blow_enabled` true is refused with `blow_polarity_unproven`.
- **Start-up.** cycle.json is read once and its Z timing model replaces the built-in one. An unreadable cycle.json keeps the built-in
  model (`assumed`); an unreadable feeders.json means no feeder is used. Both are journalled as `config.file_unreadable`.
- **Park, shown and not resolved.** `machine-state.json` gives park X 560, Y 94.2 mm, and the code default is 557.0, 118.1 mm.
  `/api/cycle/data` shows both and the value in use (the file's, as before). Nothing chooses between them.
- **The journal.** `journal_store.py`: `CLASSIFIER_VERSION` 12; the new event kind `feeder.taught` (config, info, a Persian title); the
  cause `cycle_data` (a refusal of this step's own checks), which is the first refusal rule (`^Cycle data refused`). Every write route
  records `config.changed`; teaching also records `feeder.taught`. `journal_service.py` watches `feeders.json` and `cycle.json`.
  `docs/JOURNAL.md` has the tables.
- **The page's refusal texts.** `webui/index.html`'s `REFUSAL_CODE_FA` has one Persian sentence for each of the 43 codes that the step-15
  section and its routes can answer with (test (24) of `scripts/test_cycle_data.ps1` checks it). Text only: no card, button or form uses
  them yet (step 16).
- **`.gitignore`.** `/feeders.json`, `/cycle.json`, `/run-plan.json`, `/run-state.json`, their `.bak` copies and the temporary copies.

**Found while building.** (found by the tests, fixed in this step)
1. Under PowerShell 7, `ConvertFrom-Json` turns an ISO-8601 text into a `DateTime`, so the server refused its own `cycle.json` and
   `feeders.json` on read-back ("taught_at is not a text"). Fixed: the times are kept as the `o` text the server wrote (`ConvertTo-CycleStored`),
   and the text check accepts a `DateTime`. Windows PowerShell 5.1 keeps the text, so the fix is the same on both shells.
2. An empty JSON object (`"tips": {}`) gives `PSObject.Properties.Name` one `$null` name, which was read as a key `''` and refused a
   fresh `cycle.json`. Fixed: `Get-CycleKeys` at every key read.
3. `scripts/test_page_board_reports.mjs` failed on six step-15 codes that the server writes as literals (`calibration_frame`,
   `calibration_missing`, `calibration_unreadable`, `gantry_position_unread`, `offset_missing`, `top_link_missing`). The check is an existing
   one and was not changed; the fix is the `REFUSAL_CODE_FA` entries above (extended to 43 codes in review, see below), as step 13 did for its codes.
4. `scripts/test_journal_store.py` pinned `CLASSIFIER_VERSION` at 11 and a reclassification check expected "11", and `docs/JOURNAL.md`
   lacked the two new kinds. Both fixed: the pins are 12 and the tables have the rows.

**Found in review, and fixed in this step.**
1. A package, reject, tip or board-point field with no default was read as 0 when it was absent. Now it is refused, and the sentence names
   the field (`Test-CycleRequired`).
2. A field the server does not know was dropped on read, so a hand edit with a misspelt name was lost on the next write without a word.
   Now it is refused, at file level and in every section.
3. A key not written as the server writes it (`"03"`, `"02"`) was accepted and renamed. Now it is refused.
4. A file's `blow.enabled: true` was switched off on read. Now it is refused with its reason, and the operator sets it to false by hand.
5. A change the reader would not read back is now refused before the save (`readback_refused`). Test (18): a pick depth of 92 mm, from a
   tip delta of -50 mm, is outside the reader's ±50 mm, and nothing is written.
6. A feeder depth needed no pocket check and no taught feeder before it was recorded (and an untaught feeder got a record of its own). It
   now needs the pocket within 1.0 mm by belief, a taught feeder, a settled gantry not off target, a head that has not restarted, and a
   nozzle that is neither in nor holding a Z move (`Get-NozzleWorkGate`, `Get-GantrySettledProblem`).
7. The Persian sentences covered 32 codes. The step-15 section and its routes answer with 43. Test (24) reads the codes and checks each one.
8. Choice words (`touch`, `bottom_focus`, `pneumatic`, `unknown`, `before_pick`, `after_pick`) were not exact in a file. Now they are; the
   routes still accept them in any case.

**Deviations from the plan.**
1. A board point carries two fields the plan did not list: `datum_id` (the datum it was touched under) and `offset_measured`.
2. Bottom focus is converted from focus steps to mm with `z_pulses_per_mm` before it is stored; the plan wrote the difference of steps.
3. `Get-PickDepth` and `Get-PlaceDepth` are pure functions with tests, and no route calls them yet. The routes that write them are the
   executor's (later steps). They also take the cycle data and the depth limit as arguments (`Get-PickDepth($feeder, $n, $cycle, $zMax)`,
   `Get-PlaceDepth($n, $x, $y, $pkg, $cycle, $zMax, $datumId)`), where the plan wrote `Get-PickDepth($f, $n)` and `Get-PlaceDepth($n, $x, $y, $pkg)`,
   so that the arithmetic is tested on objects, with no file and no machine.
4. Blow may be stored as off and is refused on. The plan allowed the file to say `enabled: false` only, and did not say what a route
   does with `true`; it is refused.
5. The Z timing model from a measurement is typed in by the operator from the step-13 measurement. The server did not measure it.
6. Every mutating route is a POST. A GET to one is a 404.
7. The `REFUSAL_CODE_FA` entries are on the page, which the plan puts in step 16. They were required by an existing check (see Found, 3).
8. The plan's line numbers for the park and the teach gate are stale (the park defaults are at 2717-2718, the gate is `Get-GantryReadyProblem`).
9. The pocket check (1.0 mm, by belief) is not in the plan. It makes a feeder depth need a calibration with a top link and offsets, so no
   depth can be recorded before the calibration exists.

**⚠ Residuals as built.**
- **⚠ Every pick and place depth is a commanded depth, not a measured one.** The head board acknowledges nothing, so a stored depth is
  the depth this server sent. A feeder's pick depth is recorded at the moment the operator presses record. The server refuses unless the
  nozzle is within 1.0 mm of the pocket **by its own belief** of the nozzle's place (the gantry counter plus the calibration's top link and
  offset). That is a tolerance on a belief, **not a sensor**: nothing sees the part, the tip or the pocket, and the check is only as good as
  the counter, the calibration and the offsets it adds. A nozzle 0.9 mm off the pocket passes.
- **⚠ The Z timing model written by `/api/cycle/z-timing/set` is the operator's figure, and it is live.** A too-small `ms_per_mm` or
  `base_ms` lets a nozzle be counted as up sooner than it is, and the travel allowance is only as good as that count. Nothing checks
  the figure against the step-13 measurement that produced it.
- **⚠ The board surface and the touched area are a model.** A plane through the touch points, with a target accepted inside their hull
  plus 3 mm. Nothing checks what lies under a placement, and no executor uses the surface yet.
- **⚠ The feeder visit moves the gantry.** It is the only motion in this step. It takes the gantry's gates and the step-13 travel
  allowance, and nothing checks the feeder or the board under the top camera's path beyond those. The soft limits are the host's
  own: no controller or drive enforces a travel limit, so a soft limit that is wrong is not caught by anything else.
- **⚠ The reject station is a recorded point with a drop depth.** Nothing checks that a bin is under it.
- **⚠ Blow is not switchable.** The blow valve's polarity is unproven, so `blow.enabled` stays false and `/api/cycle/set` refuses true.
- **⚠ The park position is two values, and the file's is in use.** Shown, not resolved. Until the owner decides, a park move goes to
  560, 94.2 mm, and the code default is 557.0, 118.1 mm.
- **Teaching reads the gantry and trusts the operator's word for the pocket.** The position is `?DPOS` converted to mm, soft-limit
  checked, and recorded under the current datum. The top camera centred on the pocket is the operator's judgement.
- **A datum mismatch is shown, not refused.** Points and feeders taught under another datum are kept and counted. Decision 1.
- **Nothing reads most of the stored values yet.** `r_timing`, the placement press, the pick bite, the hover, the dwells, the pocket angle,
  the interval, the settle, kind, advance and enabled are stored and checked, and no executor uses them.
- **The standing residuals are unchanged.** The E-stop is single-channel and needs a person, and it is the only stop known to reach all
  three controllers. There is no external device monitoring (EDM) and no guard interlock. No controller or drive enforces a travel limit;
  the soft limits live only in this host. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing, so a Z height is a
  belief. The effect of 106r on a Z lift is unproven.

**Decisions for hamed (not taken here).**
1. A datum mismatch: shown and kept (as built), or refused for a placement target and a teach?
2. Bottom focus: a tip delta from focus needs both nozzles calibrated (as built). Accept a single calibrated nozzle with its reference?
3. Blow: refused on (as built). Its polarity is the open question (docs/udp-protocol.md §10.30).
4. Teach: ARM and the Test-GantryReady rule (as built), including the refusal of a `corner_manual` datum while switch homing is available.
5. A pick depth: no ARM, but gated (as built). Confirm, since the depth is recorded with the nozzle at its height belief and over the pocket by belief.
6. The two extra point fields, `datum_id` and `offset_measured` (as built).
7. Every mutating route is a POST (as built).
8. Teaching writes both `config.changed` and `feeder.taught` (as built).
9. The park position: which value stands, the file's 560, 94.2 mm or the code default 557.0, 118.1 mm? Shown, not resolved.
10. The Z timing model from a measurement: written live (as built). Should a change to it wait for a Reset or for ARM, and should the figure come from
    the server's own measurement of the step-13 strokes rather than typed in?
11. The pocket tolerance: 1.0 mm by belief (as built, `$cycleReachMm`). Is 1.0 mm the figure, and should a calibration be required first (as built)?
12. Required fields have no default (as built): a missing package thickness, tip delta, reject position or board-point field is refused.
13. Unknown and non-canonical keys are refused, not dropped or renamed (as built).
14. The depth route syncs the hardware state first (as built), as teach and board-touch do.

### Tests
- `scripts/test_cycle_data.ps1` (new): 208 checks, 0 failures, exit 0, under pwsh 7.4.6 on Linux and the fa-IR culture. It covers the plane
  fit and hull, a target outside the touched area, the tip arithmetic in both directions, missing inputs as codes, a depth over
  `z_max_down_mm`, the teach gates, the stored `datum_id`, an interrupted atomic write leaving the old file, a torn file refused and
  left byte-identical, NaN and infinity refused, the route wiring, the park report, the Z timing model at start-up, the package and
  reject routes, the board touch pair, the focus refusal, and the journal kinds and rule order. The review added (15) to (24): required
  fields, unknown and non-canonical keys, the blow switch in a file, case-sensitive choice words, the read-back refusal, the depth gates
  (head restart, busy window, unconfirmed hold, gantry moving, a pending move, off target across depth, teach, touch and reject), the
  pocket tolerance, the absolute positions, the defaults and nominal thicknesses, the GET-only views, and the Persian sentence for each code.
- Mutation check, 14 mutants of the step-15 code (sign of the top link and of the tip, the missing `.bak` seed, the culture of the
  number format and parse, the interval and 1206 defaults, the visit's Y, the Y scale, the missing `.bak` on write, the rule order, the
  teach's soft limit, the place margin): each is killed by `test_cycle_data.ps1`, which exits 1 for every one of them. The four that
  survived the review's first pass (M1 and M6, the top-link X sign; M7, the interval default; M8, the 1206 nominal; M9, the visit's Y; M10,
  the Y scale) are killed now. M5 stops the script part-way (its checks after the culture parse fail first), and it still exits 1.
- `scripts/test_page_board_reports.mjs`: 57 PASS, 0 failures, after the `REFUSAL_CODE_FA` entries (Found, 3), and after the sentences the
  review added for the step-15 codes that had none (test (24) of `test_cycle_data.ps1` checks every one).
- Full suite `scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`, pwsh 7.4.6 under Linux: 25 passed, 0 failed, 0 not run,
  exit 0 (the baseline was 24; the one added is `test_cycle_data.ps1`). The first run of this step had one failure, the page check in
  Found, 3; the rerun after the page change passed.
- `scripts/test_journal_store.py` (276 PASS lines, 0 FAIL) and `scripts/test_journal_service.py` (166 PASS lines, 0 FAIL), each under python3.8
  (3.8.20), python3 (3.13.16) and the OpenCV environment's interpreter (3.13.16). The store test has the `cycle_data` rule-order and
  classification checks, and the archive now checks `feeders.json` and `cycle.json` and their `.bak` copies.
- A diff check: `webui-server.ps1` has no removed line (five hunks, all insertions: 1,486 lines added and none changed), so the 106r comment and every other
  existing check are unchanged. The added code uses none of the Windows PowerShell 5.1 exclusions (`??`, ternary, `-AsHashtable`,
  `-Parallel`, `Join-String`, `&&`, `||`).

**Not yet.**
- Nothing has been run on the machine. The suites use stubs, simulators and loopback.
- Windows PowerShell 5.1 has not been run; the suites ran under pwsh 7.4.6 on Linux.
- The page (step 16): no card, button or form calls these routes.
- The executor and the run plan (later steps): nothing moves a nozzle to a feeder or a board point from these files.
  `Get-PickDepth` and `Get-PlaceDepth` are unused by any route.
- Blow on, a measured Z height, racking detection, travel limits enforced by a controller or drive, and the effect of 106r on a Z lift.

## 2026-10-21 (journal step 10) — the page's last four records views; the runner, the repeat test and the wobble test write records; a STOP now ends the fiducial read, the runner's start and the wobble sequence before their next move; the browser's old repeat history is moved into the journal once

**What changed.** Tab 9 gets its remaining four views: «🏭 تولید» (the production report by day or shift, with a shift editor that posts the `shifts` setting), «🔧 نگهداری» (the usage counters, with «صفر کن» as a marker that deletes nothing), «📏 اندازه‌گیری‌ها» (repeat tests, wobble tests and homings, failed and aborted ones included) and «🎯 تنظیمات و کالیبراسیون» (the history of the nozzle offsets, the machine-state and job files, and the vision-calibration activations). The page's hooks now write records as well. The runner writes `run.start` once its fiducial read has passed, `run.end` as cancelled for a stop, a replaced paused list or a run with no moves, and `run.paused` from a run that was going, and the production record carries the same `run_uid`. `motionRepeatTest` writes one `repeat_test` record for each test the operator confirmed, done or aborted with its reason. `run4PointRunoutTest` writes one `wobble` record, done, failed or aborted. A one-time move copies the browser's `smtRepeatHist` into the journal. A STOP, Disarm, pause or cancel during a fiducial read now ends the read before its next mark, and starts no run; a STOP during a wobble sequence ends it before its next rotation (see below). No `journal_store.py`, `journal_service.py` or PowerShell file changed. The files changed are `webui/index.html`, `scripts/test_page_journal.mjs`, `scripts/test_journal_store.py` and the two docs.

**Why it is safety-relevant.** The STOP path (`stopAutoJob`), the pause path (`pauseAutoJob`), the repeat test's motion routine (`motionRepeatTest`) and the wobble routine (`run4PointRunoutTest`) now call the journal. The calls were added after the action they report, not in front of it: each one posts to the outbox, which is asynchronous, and each is wrapped so that a throw cannot reach the code it records. The journal's requests are the only new requests, and each is made after the action it reports. The stop, pause and cancel routines themselves (`stopAutoJob`, `pauseAutoJob`, `emergencyStop`, `abortServerFetches`) are unchanged. What did change is where the page reads a STOP. In each place below the change only ever asks for less motion after a STOP:

- **The fiducial read** (`readFiducials`) checks the STOP count before each mark it would move to, and once more after the last mark, which had no check of its own. Before, a STOP during a read did not stop the next mark's camera move (the page asked for it; whether the controller would have refused it is not checked here), and a STOP during the last mark's read did not stop that read's result from being kept.
- **The runner's start** (`prepareRun`) starts no run and no manual step when a STOP, pause or cancel came during the read, and `journalRunBegin` refuses the same way. Before, a run or a manual step whose last mark was read during a STOP went on to its placement move.
- **The wobble sequence** (`run4PointRunoutTest`) checks the STOP count before each rotation and before its return to zero. After a STOP it asks for no further rotation and no return to zero. Before, it went on with its rotations and turned the nozzle back to zero after the stop.
- **The repeat test** (`motionRepeatTest`) moves as before. Its `abort(reason, text)` now records any end that follows a STOP or Disarm as `stop_during_test`, whatever the test was about to report, so a stop is not recorded as a marker the camera cannot see.
- **The wobble's exception path** (an exception out of `rotateNozDeg`) now re-enables its button and records the test as aborted with reason `exception`. Before, the button stayed disabled until the page was reloaded, and nothing was recorded.

⚠ **The record is not a safety function**: a journal outage costs the record, not the stop.

**Requests, and STOP.** Every journal request still goes through `journalFetch`, into `journalInflight`, so STOP and Disarm never abort one, as in the 2026-10-20 entry. The requests this step adds are: `POST /api/page-event` (`run.start`, `run.end`, `run.paused`); `POST /api/measurements` (repeat and wobble tests, and the migration); `POST /api/usage/reset` (through the outbox); `POST /api/settings` for the shifts (sent at once, and queued only when the service cannot be reached or does not answer within 8 s); and `GET` of the production report, the usage counters, the measurements, the configuration history and the vision-calibration history, when their views are opened or refreshed. The production record's body gains a `run_uid` field. The PowerShell server re-serialises the body (`ConvertFrom-Json`, then `ConvertTo-Json`) and keeps the field in `production-log.jsonl`, and the journal's reader keys the run by it (`_project_production` in `journal_store.py`), so the page's `run.start` and that line are one run. `scripts/test_journal_store.py` section 11 checks it.

**Residuals, as built.**

- ⚠ The records say what the page asked for and what it saw. A `run.end` with `end_state: 'cancelled'` says a stop was requested, not that the gantry stopped. A `stop_before_start` says a STOP was seen before the first move, not what the gantry did after it.
- ⚠ The repeat-test and wobble figures are the page's measurements, not a certified calibration. The wobble's camera scale is not verified: its verdict says so, and its record carries `certified_0201: false`. The migrated `smtRepeatHist` rows are the old browser history, and are marked as such.
- ⚠ The usage counters count commands sent, not actions confirmed (the view says so). A «صفر کن» marker is not evidence that a nozzle was cleaned or a part was changed; nothing is deleted, and the lifetime total stays.
- ⚠ The E-stop is still not recorded: its input reaches no controller, so a press is not in the journal, and the records above never show whether the E-stop was pressed.
- ⚠ The standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; no software stop is proven to reach the head board's Z lifts, and the effect of `106r` on a Z lift is unproven.
- ⚠ After a STOP during the wobble test the nozzle is left at the angle the sequence stopped at: the page no longer turns it back to zero. The on-screen line and the log say so. Check the nozzle before the next move.

**Tests.** `scripts/test_page_journal.mjs`: 378 checks pass. Its new sections 11 to 18 and its section 10 extension against the real `journal_service.py` cover the four views, the shift editor, the reset marker, the repeat and wobble records for every end they can reach, the runner's start, end and pause records with one `run_uid`, and the migration. Against the real service the repeat and wobble rows read back, the shifts reach the production report as a saved setting, the reset appears as a maintenance event, and the migration reaches the service once. `scripts/test_journal_store.py`: 297 checks pass on Python 3.13, Python 3.8 and the camera environment's Python; its new section 22 stores the measurement bodies as the page sends them, once each, and checks the kind filter, the refusal of an unknown kind, that `run.paused` writes no run row, and that the route-test report counts a completed run once and lists a cancelled one apart. `scripts/test_journal_service.py`: 166 checks pass on the same three interpreters. `scripts/run_ps_tests.ps1` under pwsh 7 on Linux passes 17 of 17. No `.ps1` file changed.

**Not verified.** No browser has run the page: layout, Persian rendering and Edge's behaviour are not checked. Windows PowerShell 5.1 has not run anything here. Nothing has run on the machine, and no datagram or request went to any machine address: every test used loopback or stubs.

## 2026-10-21 (merge of the journal track into the production-cycle track) — the window's close posts a STOP to the second door before the journal's disarm, the held report port has one cause, a STOP through the door counts as two stops in the record, and each close of the window counts as one

**What changed.** `track-journal` (journal steps 8 to 11: the launcher's journal, the records hub and views on the page, the Excel export) was merged into the branch holding production-cycle steps 8 to 15 and the step-11 pacing. The merge writes no new behaviour for the machine. Where both sides touched one thing, this is how both survive:

1. **The window's close.** Journal step 8 (2026-10-20, above) wrote it as: the disarm POST (5 s), `launcher.session_end`, 500 ms, the kill. Production-cycle step 10 (2026-10-20, above) wrote it as: a POST to the server's second stop door on Port+1, the disarm POST, the kill. Merged: the door POST (2 s, no `Origin`, in a `try` of its own), the disarm POST (5 s, in a `try` of its own at its call site, its result recorded as `disarm_post`), `launcher.session_end`, 500 ms, the kill. The launcher records nothing about the door's POST.
2. **One cause and one classifier version for the held report port.** The journal step 9 entry (above, "A name not changed here") left two names for one condition, `head_reports_unheard` (journal, `CLASSIFIER_VERSION` 6) and `board_reports_unbound` (production-cycle, version 12), as an open item. The merge keeps `board_reports_unbound`, the broader rule (it also covers Reset, `/api/head/z-home` and the armed variant). `head_reports_unheard` is removed from `CAUSES`, from `REFUSAL_RULES` and from `docs/JOURNAL.md`; its checks in `scripts/test_journal_store.py` moved to the surviving name with the same inputs and the same expected classification (a refusal and a warning), and a check that the old name is gone was added. Neither name had shipped, so no stored row carries the old one. `CLASSIFIER_VERSION` is 13, above both sides' values, so a database stored under either is re-classified at its next start.
3. **The page's second Persian entry for the same refusal.** The journal track's `REFUSAL_FA` rule `/cannot hear the boards/` stays in the page, after the three production-cycle rules for the same condition, which take every text the server sends for it. It is therefore not reached by any text the server builds, and is kept as written rather than removed. Removing it is a decision for the owner.
4. **The stop count** (the double count and the count at each close of the window, in the residuals below).

**Statements in the entries above that the merge makes incomplete.** They stay as written and are corrected here. Journal step 8, "Why it touches safety": "The window-close disarm is the only stop the launcher asks for" is now the second of two (the door's STOP comes first). The same entry's "The launcher sends nothing new to the machine: the window-close disarm POST, its URL, its timeout and the `Stop-Ours` kill after it are unchanged" holds for those four, and the launcher now also posts to the server's own door on localhost, which makes the server send its stop frames. Its "It does not delay the disarm POST itself, which goes first": the door's POST goes first now, up to 2 s; the launcher's own writes still delay neither POST, because it writes nothing between the window's exit and the disarm's result. Journal step 9, "A name not changed here" and "`CLASSIFIER_VERSION` stays 6": settled as item 2 says, and 13 is the merged version.

**Why it touches safety.** The window's close is the one place the launcher stops anything. With the merge it asks for two stops, a door STOP and then the disarm, in that order, each in a `try` of its own, so neither can skip the other, the record or the kill. The disarm goes up to 2 s later than journal step 8 sent it (not measured), and the 500 ms wait for the record still follows it. The page's STOP, the server's stop core, the second door and every stop frame are exactly as the production-cycle track built them; the merge changes none of them.

**Residuals, as built.**
- ⚠ A launcher that cannot reach the door still disarms, and nothing in the launcher's record says whether the door was reached: a POST that fails or times out is swallowed. A STOP the door accepts is journalled by the server (`safe_state` with cause `sentinel_stop`), so its absence there is the only trace.
- ⚠ From the window's exit to the kill, worst case: 2 s for the door, 5 s for the disarm, 500 ms for the record, plus the launcher's writes after the POSTs. Not measured on the machine.
- ⚠ `disarm_post` = `ok` still means only that the server took the request and answered it, and the door's answer is not read at all. Nothing acknowledges any stop frame: no drive, axis or vendor board confirms it.
- ⚠ A STOP the page sends while the second door is listening is recorded as two stops: the door's carry-out (`sentinel_stop`) and the `/api/stop` beside it (`software_stop`), and the journal merges neither (production-cycle step 10, decision 3). With the journal track's header chip «🛑 N توقف امروز» and the maintenance view's `machine|stops`, both sum `v_stop`, a press counts twice in each. Checked on two such rows in the store (`v_stop` 2, `machine|stops` 2), not with a real press. The count is a record, not a measurement of how often the operator pressed STOP; nothing is gated on it. Merging the pair is open for the owner, as the production-cycle track left it.
- ⚠ **Every ordinary close of the launcher's window now counts as one stop**, and no press is involved. The close step posts a STOP to the second door on every close, whether or not the machine is armed and whether or not anything ran (as long as the server is up), and the server records that as a `safe_state` with cause `sentinel_stop`, severity stop. The disarm that follows is `operator_disarm`, an info row the count leaves out, which is why the journal track's own close (the disarm alone) added none. So the chip «🛑 N توقف امروز» and `machine|stops` rise by one at each close of the window, and a day's stop count reads higher than the number of times anyone pressed STOP or anything faulted. Whether a close with nothing armed should be left out of the count is for the owner to decide: nothing in the merge changes the count and nothing in the store tells a close from a press except the disarm row that follows it. The three cases (a window close 1, a press with the door listening 2, a disarm alone 0) are pinned in `scripts/test_journal_store.py` as the state of the record today, and were checked on rows in the store, not with a real close.
- ⚠ **A decision for the owner, not taken by the merge: the page test's port list.** `scripts/test_page_stop.mjs` section 9b used to allow the page to talk to 8080, 8082 and 8083 only; it now also allows `POST /stop` to the door's port (8081, or 8086 after the 8085 fallback), because the production-cycle track's page sends its STOP there too. That widens an existing pin by one method and path on one more port, with the loopback host and nothing else, and a mutant that adds a query string to the door's URL still fails it. Whether the pin should instead name the pair (the page's port and that port plus one) is the owner's to say.
- ⚠ **The settings view's file list.** The records hub's settings view offers `machine-state.json` and `job.json` only (`JOURNAL_CONFIG_FILES`, pinned by a test), while the service also watches the production-cycle track's `feeders.json` and `cycle.json`. Their changes are journalled and archived and cannot be picked in that view. That is what the merge produced and not a decision; adding them is a change to the page and to that test, left for the owner.
- ⚠ The journal's requests still never abort on STOP or Disarm (decided 2026-10-21, above), and the page's STOP still goes to the door and to `/api/stop` together. `scripts/test_page_stop.mjs` section 9b allows exactly `POST /stop` to the door's port (8081, or 8086 after the 8085 fallback) and nothing else beyond 8080, 8082 and 8083.
- ⚠ The journal is a record and not a safety function: it stops nothing, prevents nothing and detects nothing in time. The standing residuals are unchanged: a single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven. The E-stop input is mapped to no controller, so pressing it cannot be recorded, and there is no E-stop event kind.

**Tests.** `scripts/run_ps_tests.ps1` on the merged tree under pwsh 7.4.6 on Linux with node 22: 27 passed, 0 failed, 0 not run. `scripts/test_journal_store.py` passes on Python 3.13 (333 checks), on the camera environment's 3.13 and on Python 3.8 (332 each, the openpyxl cross-check skipped there); `scripts/test_journal_service.py` (175), `scripts/test_evidence_archive.py` (18), `scripts/test_vision_core.py` (101) and `scripts/test_camera_v2.py` (172) pass on every interpreter that can import their modules (the 3.8 interpreter here has no OpenCV, so the last two did not run on it). The first full run of the merged tree had three failures, all from the merge, and each was fixed as follows:
- `scripts/test_stop_sentinel.ps1` reads the launcher's syntax tree and wanted the disarm POST in a `try` of its own after the door's. The journal track had moved the POST into a function, so the call site is now inside a `try` and that check passes unchanged. **A second check in the same section 9k was weakened by the merge and is made strict again** (found by the review of the merge): "the door's POST is in the window-close step, after the browser has exited" took the first `WaitForExit` in the file, and the journal track had added one earlier in the file, inside `Stop-Ours`, so a door POST moved above the browser's start still passed. It now takes only the wait on the browser's process (`$ui` or `$uiProc`), requires exactly one, and requires the POST after it. A launcher with the door POST moved above the browser's start fails it (107 checks, 106 pass), and the real launcher passes.
- `scripts/test_cycle_data.ps1` pinned `CLASSIFIER_VERSION = 12`; it is pinned to 13, as exactly, with a comment saying why.
- `scripts/test_page_stop.mjs` pinned that the page talks only to 8080, 8082 and 8083; it now also allows `POST /stop` to the door and nothing else. A mutant that adds a query string to the door's URL fails it.
Two of the journal track's checks in `scripts/test_stop_core.ps1` could not hold as written: they pinned the old wording of the head reset's held-port refusal (`UDP … is not open on this PC (…)`) and the journal track's own page rule as the first to match it. They are moved to the production-cycle wording and its first-matching page rule, which are the ones the server and the page now have: the same text is still required to reach a Persian entry, with no E-Stop required, and the server's own text is still pinned in three places. The Persian is now resolved through `REFUSAL_CODE_FA`. Two mutants (the code's Persian replaced by English; the journal's generic rule moved ahead of the specific one) each fail the check. `scripts/test_journal_store.py` has the version pins at 13 and the migrated checks for the removed name, and three new checks for the stop count above. `scripts/test_stop_core.ps1` has two new checks that pin the journal track's page entry `cannot hear the boards` as kept and behind the production-cycle entries for the same condition (a mutant that moves it ahead fails them and the older check).

**Not verified.** Windows PowerShell 5.1 has not run anything here, and the launcher's top level needs Windows and has not run since the merge. Nothing has run on the machine, and no datagram or request went to any machine address: every test used loopback or stubs. No browser has run the merged page, so the header with the journal's chips and banners beside the production-cycle track's board bars is checked by the page tests' structure, not by eye. Excel itself has not been run on the workbooks. A real STOP press has not been counted in the record. The entries of this log are kept in the order each track wrote them, none reordered or changed: the journal track's four entries were placed among the production-cycle entries by date, after the production-cycle entries of the same date. The production-cycle track's own order has its step 9 (2026-10-21) before its step 10 (2026-10-20), as it was written, and the merge leaves that as it was.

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

## 2026-10-21 (merge of the 0201 track into the merged app) — the calibration card's commands now meet the production-cycle track's STOP gates and Z rules, the Z timing measurement joins the page's guarded routines, the held report port keeps one cause (a third name removed), and the 0201 entries sit among the others by date

**What changed.** `track-0201` (the 0201 accuracy plan's commits C5 to C8: the calibration card that runs the camera service's plans, block 3's nozzle axes, the on-nozzle part check, the calibration history and rollback, and one journal commit) was merged into the branch that already held the production-cycle track (steps 8 to 15, with the step-11 pacing) and the journal track. The merge writes one new behaviour for the machine, an extra refusal (item 5). Where both sides touched one thing, this is how both survive:

1. **Three places in `webui/index.html` were written by both sides.** `setTab` keeps the 0201 line that loads the card's active record and draws block 3 and the part check, and the journal's `journalViewShown()` for the records hub. The repeat test (`motionRepeatTest`), the wobble test (`run4PointRunoutTest`) and, without a conflict, the fiducial read (`readFiducials`) keep the journal track's whole body, with its STOP checks (a STOP or Disarm ends each before its next move) and its record, and are reached through the 0201 track's `pageMotion()` wrappers: a plan of the card refuses them while it runs. That refusal comes before the body, so it leaves no measurement record: it is not a test. The bodies are byte-identical to the journal track's (the merged `*Run` functions differ from its functions by the name line only).
2. **`REFUSAL_FA`.** The 0201 track's reworded "Z position unknown" entry and the added "press Reset" entry sit with the production-cycle and journal entries. No entry of any side was removed by the merge: the one entry of the 0201 file's table that the merged table does not hold as it was, `Nozzle down … raise it`, is a base entry that the production-cycle track itself reworded.
3. **One cause for the held report port, and it had a third name.** The recorded decision settled `head_reports_unheard` (journal) against `board_reports_unbound` (production-cycle). The 0201 track's commit "The journal classifies the head reset's refusal when the boards' reports cannot be heard" had added a third name for the same condition, `head_reports` (a refusal, a warning, a rule on "The head reset cannot hear the boards' reports", a row in `docs/JOURNAL.md`), without a version bump. The merge keeps `board_reports_unbound` only: `head_reports` is removed from `CAUSES`, `REFUSAL_RULES` and the cause table; `board_reports_unbound`'s rule already matches that text, and `scripts/test_journal_store.py` already held that exact input expecting that classification, so no check was dropped, and checks were added that the third name is gone: from the store (`CAUSE_INFO`, the rules, the stored rows) and from the cause table of `docs/JOURNAL.md`, whose checks until then went from the code to the docs only, so a stale row there would have passed; they now also require every row of that table to be a cause `CAUSES` has, and the held-port condition to have exactly one row (`board_reports_unbound`). It had not shipped, so no stored row carries it. `CLASSIFIER_VERSION` is **14**, above both sides' values (13 and 5), so a database stored under either is re-classified at its next start. The two pins moved from 13 to 14 in `scripts/test_journal_store.py` and the one in `scripts/test_cycle_data.ps1`, each with a comment, as exact as before.
4. **Persian for the card's refusals.** The card's `VCAL_CODE_FA` had Persian for `run_busy` and `gantry_not_delivered`; the production-cycle server refuses with five more codes through `Send-Refusal` (`head_rebooted`, `gantry_board_restarted`, `board_reports_unbound`, `board_reports_unbound_armed`, `head_reset_unbound`), which `scripts/test_vcal_page.mjs` requires the table to word. They are worded in the card's own form (the plan stopped where it was and sent nothing more, then the remedy). The wording is this merge's, not the owner's. The card's fallback for a code it does not word now passes the code to `translateRefusal(msg, code)`, so a Z, rotation, lamp or move refusal that carries a production-cycle code (`stop_pending`, `stop_halted`, `z_down_*`, `nozzle_down_board`, …) is worded by the page's `REFUSAL_CODE_FA` and not left in English. Both are pinned by tests, each with a mutant.
5. **The Z timing measurement joins `pageMotion()`.** `zTimingMeasure` (production-cycle step 13: one request that the server runs as a sequence, a Z lift down, the head board's reports, then up) is a routine that moves the machine by itself, in the sense of the 0201 card's own rule, and neither track knew of the other: the card's guard was written without it, and it was written without the guard. It is now `zTimingMeasure` → `pageMotion('zTimingMeasure', …)` → `zTimingMeasureRun`, with a Persian name in `PAGE_MOTION_FA`, so it is refused while a plan runs and a plan is refused while it runs. The page now has 20 such routines. Only refusals were added. It is a decision for the owner (below).
6. **The log.** Both sides appended to the end of this file, so every entry from both sides is kept whole. The 0201 track's seven entries sit among the others by date, after the entries already there of the same date: the four dated 2026-10-20 before the production-cycle track's "2026-10-21 (step 9)", and the three dated 2026-10-21 at the end. Each side's own order is as it was written (the production-cycle track's step 9 dated 2026-10-21 still comes before its step 10 dated 2026-10-20).

**Statements in the entries above that the merge makes incomplete or false.** They stay as written and are corrected here.
- 2026-10-20 (0201, C5): "`webui-server.ps1` is not changed" and "Every command goes through the routes and refusals that were there before." The 0201 track's routes are the same four (`/api/moveto`, `/api/head/z-to`, `/api/head/r`, `/api/camera/light`), but the server they now reach is the production-cycle track's: each of them also refuses while a STOP is being carried out (`stop_pending`) and while a STOP has halted the machine until ARM (`stop_halted`); a Z DOWN also refuses while the gantry is moving or its state is not read, and while a feeder stroke is running (`z_down_gantry_moving`, `z_down_no_gantry_state`, `z_down_feeder_stroke`); and a gantry move longer than `travel_jog_mm` refuses while a nozzle is believed down (that rule was there at the base; step 13 widened what counts as down). The card already ends its run on any refusal whatever its code, and sends nothing more; what the merge adds is that these refusals now exist, and that the card words them (item 4).
- 2026-10-20 (0201, C5, review): "It counted 17 routines; there are 19": the page has 20 self-moving routines (item 5). "Python 3.8 was only compile-checked" and, in C8, "`test_vision_core` and `test_camera_v2` did not run under 3.8": they ran here under 3.8.20 with OpenCV 4.8.1 and NumPy 1.24.4 taken from a package cache through `PYTHONPATH` (nothing was installed).
- 2026-10-21 (0201, C8): "Activation is recorded in the page's job log only: no journal event records it, so a rollback is not in the journal", and the same sentence in `docs/camera-integration.md`. It did not hold on the 0201 branch either, because the journal service already watched `vision-cal/active.json` at the base: while that service runs, each activation or rollback is recorded as a `config.file_changed` event and a `vcal_activation` row (the records hub's settings view lists them, `/api/vcal/history`), and a «↩» write to `nozzle-calibration.json` is a recorded file change in the same way. It is the service's watcher that sees it: with the service stopped nothing records it, and the journal has no event for the operator's confirm. A dated note under the sentence in `docs/camera-integration.md` says so.
- 2026-10-21 (merge of the journal track into the production-cycle track), item 2 and its tests paragraph: "`CLASSIFIER_VERSION` is 13", "it is pinned to 13" (`scripts/test_cycle_data.ps1`) and "`scripts/test_journal_store.py` has the version pins at 13". After this merge the version is 14 and the three pins are at 14 (item 3), each with a comment saying why; 13 was the value of that merge and not any more. The rest of that item holds: one cause, `board_reports_unbound`.
- The test counts in the 0201 entries (for example 432 for `scripts/test_vcal_page.mjs`) are the 0201 branch's; the merged tree has 433. The counts in the entry of the previous merge (for example 333 for `scripts/test_journal_store.py`) are that merge's and are not the merged tree's either.

**Why it touches safety.** The card moves the gantry, the Z lifts, the nozzle rotation and the camera lamps from a plan, and the production-cycle track built the server-side gates that those commands now pass through. The two were built apart, so the merge is where the card's commands first meet the gates, and where a guard that orders this page's own routines meets a routine it had not seen (item 5).

**⚠ Residuals, as built.**
- ⚠ **The card's plans have not been run against the merged server.** The page's code was run against stubs and the server's gates against the server's tests; they meet only in what is written above and in what follows, read from the code and not run.
- The card is stricter than the server on the Z lifts it uses: it refuses a plan that moves the gantry with any nozzle it believes down, and it waits at least 300 ms plus 100 ms per mm after a raise (`VCAL_WAIT_BASE_MS`, `VCAL_Z_MS_MIN`), which is exactly the server's assumed Z timing model (`z_timing`, source `assumed`). If a `measured` model with longer times is set later, the server's busy window grows beyond the card's fixed minimum wait. The server counts a nozzle inside that window as down only for a move that started deeper than `z_travel_clear_mm` (10 mm), and the card's depths are a few mm, so the card is not expected to be refused on that account; that rests on the depths and not on a check, and it has not run.
- ⚠ A routine's guard against a plan orders this page's own loops only. Another window of this page, the runner on the server and anything outside the browser are not seen by it. A routine of this page that is added later has to be put under `pageMotion()` by hand: nothing finds it. This merge found `zTimingMeasure` by comparing the two sides' new functions, not by a check, and `scripts/test_vcal_page.mjs` lists the 20 routines by name.
- ⚠ **The card decides that a move has ended from `/api/status`, and since production-cycle step 9 that is a snapshot up to 1 s old.** The card's `waitUntilStopped` takes the first status that says `moving === false`, and then requires X and Y within `VCAL_REACH_TOL_MM` (0.01 mm) of the target, or it ends the plan with `move_not_reached`. The server answers `/api/status` from the state its last full sync left while that is under 1000 ms old, and `/api/moveto` syncs once after the `MOVE` is sent; `Test-GantryArrived`'s own comment says an axis can read idle before its move has begun. So a snapshot taken before the move began can say `moving: false` at the old position (the plan then stops with `move_not_reached`, safely and without a move wrongly counted as done), and one that says `moving: true` can make each short move wait up to about 1 s. Read from the code, not run: a 30-move plan may stop early or be slow on the machine, and is to be checked on the first plan, with a hand on the E-stop. No code is changed for it unless that run shows it.
- ⚠ A refusal by the guard happens before the routine's body, so a repeat test, wobble test or fiducial read that is refused during a plan leaves no record in the journal, as a test that was never started would not.
- ⚠ The journal records an activation of a calibration record through its file watcher, and only while the journal service runs. It is a record and not a safety function: it stops nothing, prevents nothing and detects nothing in time.
- ⚠ The standing residuals are unchanged and hold for every move either side makes: a single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height and an R angle are what was sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven.

**Decisions for hamed (not taken by the merge).**
1. Keep or remove the guard on `zTimingMeasure` (item 5). It adds a refusal during a plan and nothing else; removing it restores the unguarded state of both tracks apart.
2. The Persian of the five codes in `VCAL_CODE_FA` and the fallback's passing of the code (item 4) are this merge's wording and choice.
3. The third cause name was removed under the recorded decision's rule (one name, `board_reports_unbound`), and the version made 14 by the same rule (item 3).
4. The 0201 entries sit by date after the entries already there of the same date (item 6).

**Tests.** `scripts/run_ps_tests.ps1` on the merged tree under pwsh 7.4.6 on Linux with node 22.22.0: 28 passed, 0 failed, 0 not run (the 27 of the previous merge and `scripts/test_vcal_page.mjs`). `scripts/test_vcal_page.mjs` has 433 checks, all pass; `scripts/test_page_journal.mjs` 383, `scripts/test_page_stop.mjs` 67, `scripts/test_page_board_reports.mjs` 57, `scripts/test_page_z_timing.mjs` 39. Python, every test in every interpreter that can import it (the three interpreters of this environment: `python3` 3.13.16 with OpenCV 5.0.0, the camera environment's 3.13.16 with OpenCV 4.10.0, and Python 3.8.20 with OpenCV 4.8.1 and NumPy 1.24.4 through `PYTHONPATH`): `test_vision_core` (155 checks), `test_camera_v2` (253), `test_journal_service` (175) and `test_evidence_archive` (18) pass on all three, `test_journal_store` (340 checks on the first, 339 on the other two, where the openpyxl cross-check is skipped). Three of those 340 are the checks of `docs/JOURNAL.md`'s cause table in the direction the docs checks did not go before (no row for a cause `CAUSES` lacks, no cause with two rows, one row for the held-port condition and none for `head_reports_unheard` or `head_reports`); a mutant that puts the `head_reports` row back into the table, run on a copy outside the tree, fails two of them. The first run of the merged tree had one failure, from the merge: `scripts/test_vcal_page.mjs` found the card's table without Persian for the five codes (item 4), and the merge was fixed, not the test. Two mutants of the page, each run on a copy outside the tree, are each caught: `zTimingMeasure` without its `pageMotion()` guard (the routines check names it), and the card's fallback without the code (the new check names it). Structure checks on the merged tree: no top-level name, element id, CSS selector, object key, poller or `setInterval` twice in the page (an AST pass); 261 functions and 67 routes in `webui-server.ps1`, none twice; 56 event kinds and 50 causes in `journal_store.py`, none twice.

**Not verified.** Windows PowerShell 5.1 has not run anything here, and nothing has run on the machine: no datagram or request went to any machine address, every test used loopback or stubs. No browser has run the merged page, so the calibration card beside the journal's chips and banners and the production-cycle track's board bars is checked by the page tests' structure, not by eye. The card's plans were not run against the merged server (above). The Persian wording of the five codes and of the Z timing routine's name was not reviewed by a Persian reader.

## 2026-10-21 (step 16) — the page teaches feeders, pick depths, the board surface, tips, packages and the reject bin; four controls on it move the machine (a gantry visit and the nozzle's ▲ ▼ ▲▲); every depth it shows is commanded, not measured (open for hamed)

**What changed.** `webui/index.html` only (no server file, no Python file). `webui-server.ps1` is untouched: the card calls the routes of step 15
and two that already existed.
- **The card.** «فیدرها و ارتفاع‌ها» (`#fdhCard`) at the end of the feeders tab, with its own `<style id="fdhStyles">` (every rule under `#fdhCard`,
  on the page's design tokens) and its own script between `// === FDH BEGIN ===` and `// === FDH END ===` (every name `fdh`/`FDH`). Sections:
  the feeder list (the feeders the job takes parts from, every feeder with a record, and ones added by number, each with chips: place taught or
  not, depth known or not, kind, disabled, taught under another datum); one feeder (teach the place, record the pick depth, the six settings, visit);
  the working nozzle and the Z step; the board's touch points and surface; the tip of each nozzle; the five package thicknesses; the reject bin and its
  drop depth; the Z timing model; the heights and pauses. The routes it calls are in `docs/CYCLE-DATA.md` ("The page (step 16)"). Every check
  stays the server's; the card parses a typed number (Persian and Arabic digits are read, a comma is refused) and sends nothing else it has
  checked.
- **What moves, exactly four controls.** «برو ببین» (`POST /api/feeder/visit`, a gantry move through `Start-GantryMoveTo` and its gates and the
  step-13 travel allowance) and the working nozzle's ▲ (up), ▼ (down) and ▲▲ (up to home). ▲ and ▼ are `jogNozZ` and ▲▲ is `nozToTop`, the Heads tab's own
  functions, so they take the server's Z rules (ARM, the STOP gate, the busy window, `z_max_down_mm`) and the page's `api()` handling unchanged. All four carry
  `data-motion` (the page's rule that a control that moves the machine says so), and nothing else on the card does. «برو ببین» is a routine of the page under
  `pageMotion('fdhVisit', ...)`, with its name in `PAGE_MOTION_FA`, so it is refused while a 0201 plan runs and while the job runner moves the camera. ▼ is
  refused during a 0201 plan too (`VCAL.busy`); ▲ and ▲▲ are not held back by the card at all (corrected 2026-10-22, see the step 16 review entry: the
  first version refused all three). After a visit the card waits for `/api/status` to say the gantry is idle **and** its counter is on the point sent (30 s at most, a STOP or a
  Disarm ends the wait; corrected 2026-10-22: the first version waited for the first idle read alone, which the server documents can come before a move has
  begun) and shows the gantry counter beside the point it sent. It does not say that the camera is over the pocket, and it does not say that the gantry arrived.
- **The Z step is one page-wide value.** The Heads tab's `#zStepChips` gained a 0.05 mm chip, and `setZStep` marks that row and the card's row (1, 0.1,
  0.05 mm) together. The card's ▼ **refuses** any other step (the Heads tab still offers 0.5, 5 and 10 mm) with a sentence that says so, and sends nothing; its ▲
  goes with whatever the step is (corrected 2026-10-22: the first version refused ▲ too). The Heads tab's own behaviour is the same as before except the extra chip.
- **Refusals in Persian.** A refusal that has a code is shown as the sentence for its code in `REFUSAL_CODE_FA` (no entry was added: the 43 of step 15 and the
  codes of steps 12 and 13 were there), with the server's English under it. A gate that answers with no code (the gantry and nozzle gates of steps 12 and 13,
  the profile and travel refusals) is translated by its text through `REFUSAL_FA`, as the rest of the page is; one rule was added, for the gate text
  that refuses a `corner_manual` datum. A refusal changes nothing on the card and starts no re-read.
- **When the card reads.** `GET /api/cycle/data` when the tab opens, on «خواندن دوباره از سرور», and after a write whose outcome the card cannot tell (a
  non-JSON answer, a state with no error, a lost request, one that a STOP aborted); it says that it does not know whether the file was written, and
  reads. A write that succeeds answers with the view. There is no read at boot and no poller. One request of the card is in flight at a time (corrected 2026-10-22: the first version said so and did not enforce it;
  a second press is now refused with a sentence while one is unanswered, and «خواندن دوباره» too), and a read overtaken by a newer one is dropped. A typed value that was not saved stays in its field when the section is drawn again, unless the value stored
  under it changed.
- **Not changed.** The 0201 card, the journal's views, the server's gates, the stop path and every existing check. `webui/index.html` has one removed line
  (the old one-line `setZStep`, replaced by the version above) and the rest of the diff is additions.

**Why it touches safety.** The card makes two ways to move the machine easier to reach: a gantry visit to a taught pocket, and a nozzle jog that goes toward
the board in 1, 0.1 or 0.05 mm steps, used on purpose to teach a depth by eye. Neither is new in the server (the visit route is step 15's and the Z routes are step
13's, with their gates), and the card adds no gate of its own beyond the plan guard and the step check above. It also writes the depths and the board surface
that a later executor will move by. A wrong depth taught here is a nozzle that a later step drives into a part or a board, so the way each depth is described
matters as much as the control.

**Deviations from the plan.**
1. **Forms the plan did not list.** The card also has the Z timing figures with a confirm (the plan lists the source, assumed or measured), the cycle-settings
   form (hover, press, bite, dwells, blow time, console pause: stored and checked by step 15 and read by nothing yet), a drop-depth field for the reject
   bin (the plan lists it as «a drop depth»), adding a feeder by number, and a nozzle selector. All of them call step-15 routes and none moves anything.
2. **Tips from C6 focus are a button, and the card reads no focus.** «از فوکوس دوربین پایین» calls the tip route with `source=bottom_focus`; the server answers
   `tip_focus_not_measured` until both nozzles have a bottom focus measured. The page does not show that data or compute from it. The touch source works the
   same way as the server defines it.
3. **One `REFUSAL_FA` rule** (the corner-datum gate text), which the plan did not list. No `REFUSAL_CODE_FA` entry was added: the codes already had sentences, and the new test
   now checks that each one does.
4. **The visit waits for the status instead of answering at once** (30 s). The plan names the button; the wait and the counter readout are the card's addition, so that
   the card does not say «sent» and leave the operator to guess when the move is over. It is a wait on a snapshot of `/api/status` that can be up to 1 s old (step 9). It ends
   on a status that says idle with the counter on the point sent (corrected 2026-10-22; the first version ended on the first idle read), and without a verdict on a STOP, a
   Disarm, a disarmed machine or the time, with a sentence that says what the last status read.
5. **The downward jog is limited to three steps** on the card (corrected 2026-10-22: the first version limited ▲ too), and the Heads tab got the 0.05 mm chip, to make the plan's «1, 0.1 or 0.05 mm» true on both tabs.
6. **No change to the server or to any Python file.** The plan's list for this step names the page only.

**⚠ Residuals as built.**
- **⚠ The depths the card shows are commanded, not measured.** The head board acknowledges nothing, so the figure beside a nozzle is what this server sent, and
  the card says so in its own warning and beside the Z readout. Nothing sees the tip, the part, the pocket or the board, so a nozzle can be lower or higher than
  the figure and the card cannot tell. The operator watches the tip from the side.
- **⚠ «برو ببین» reads the counter, not the camera.** It claims no arrival: it shows the counter beside the point it sent, and says that the status read idle with the counter
  on the point (to within 0.01 mm; the status rounds to 1 µm and 0.01 mm is a margin, not a measured following error), which is a statement about the controller's counter and nothing else. The soft limits it is checked against live
  only in the PowerShell host; no controller or drive enforces a travel limit, and the feeder or board under the top camera's path is checked by nothing.
- **⚠ The Z jog is open loop and the stop that reaches it is unproven.** ▲ ▼ ▲▲ take the server's Z rules, which count a nozzle as down by a model (step 13), not by
  a sensor. The effect of `106r` on a Z lift is unproven, so a STOP may not stop a Z move that has begun.
- **⚠ The guard against a plan orders this page's own routines only.** Another window of this page, the job runner on the server and anything outside the browser are
  not seen by it. The card's guard is the same as the one of the 0201 merge, and has the same limit.
- **⚠ The board surface and the tip deltas are still a model**, as in step 15: a plane through points the operator touched, tips referred to a reference nozzle.
  The card shows the verdict of the server's fit (none yet, too few, collinear, built from n points) and points left out, but nothing checks what lies under a placement.
- **⚠ The Z timing figures typed on the card are the operator's, and they are live.** The server cannot check them against the step-13 measurement that produced them
  (step 15's residual, now one button away). The card asks first.
- **⚠ Blow cannot be switched on, here or by the server.** The card has no blow switch.
- **The card's limits are hints, and the server's are the checks.** (Rewritten 2026-10-22: the number boxes are now text boxes, see the step 16 review entry; the first version drew
  `<input type=number>` with `min`/`max`.) The boxes carry the ranges the server accepts today in their `title` (the interval 10..500 ms, the Z timing figures, a package thickness up to 5 mm
  and so on). They only tell the operator; the card sends what was typed once it has parsed it as a number, and a value outside the range is refused by the server, with a sentence. If the
  server's range changes, the hints go out of step and show as a refusal, not as a wrong write. The checks the card makes of its own are that a typed number is a number (a refused box sends nothing
  and says which one) and that a package name put into a handler is 1 to 12 letters or digits.
- **The page is not a safety function.** Its wording is the stronger reminder, not a protection: the card's warning, the Persian sentence under every refusal and the
  `data-motion` mark on the four controls tell the operator what is true, and stop nothing.
- **The standing residuals are unchanged and hold for every move the card makes**: a single-channel E-stop that needs a person, and the only stop known to reach all
  three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the
  PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
  no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven.

**Decisions for hamed (not taken here).**
1. Keep the Z timing form and the cycle-settings form on this card (as built), or take them off until an executor reads them? They only store and check.
2. The 30 s the card waits after «برو ببین» for the gantry to stop (as built): longer, shorter, or no wait?
3. The 0.05 mm chip on the Heads tab and the Z step as one value across both tabs (as built), or a separate step for the card?
4. The card's ▼ refuses a Z step of 0.5, 5 or 10 mm (as built; its ▲ goes with any step since 2026-10-22). Should ▼ jog by those, with a confirm, or never?
5. Tips from focus: a button that the server refuses until C6 has measured (as built), or hide it until then?

**Tests.**
- `scripts/test_teach_page.mjs` (new; 265 checks when written, 328 after the review of 2026-10-22 (see the entry at the end of this log), 0 failures, about 0.5 s): the page's one inline script runs in node's `vm` with a stand-in DOM, a fake clock and a
  simulated server on loopback names; nothing leaves the process. It checks that each button calls its route with the right method, path and query (13 routes, no
  other); that the card sends only the fields that changed; that a refusal changes nothing; that a lost, garbled or aborted answer is followed by a read and by
  a sentence saying so; that STOP and Disarm end the visit's wait; that values from the files render escaped (hostile feeder, job, package and source names) and the
  markup is balanced; that every refusal code the step-15 section and its routes write (55 codes, found by scanning the server source, including those written
  through variables such as `$cr.code`, `$gate.code` and `New-CycleProblem`) has a Persian sentence of its own in `REFUSAL_CODE_FA`, and the gates without a code
  translate by text; that the four motion controls, and only they, carry `data-motion`; that the visit goes through `pageMotion` and the jog is refused during a plan; that no
  timer, storage, poller or boot request is in the block; that no id, name or selector clashes with the rest of the page; that the card's warning restates the
  residuals; that the page names no machine address and only loopback origins; and `node --check` of the page's inline script.
- Mutation check, two scripted passes (36 and 64 mutants, some in both), each mutant run on a copy outside the tree: removed `esc()` at six sites, `data-motion` removed
  from controls and added to one that does not move, a Persian entry removed or emptied, a route path or query changed, the visit claiming arrival, an interval or a
  boot read added, the jog's step check, the plan guard, the `pageMotion` wrapper and the single-request check removed, a draft restore removed, a typed value sent
  when unchanged, the EDM and racking words dropped from the Persian warnings, a blow switch added, a server code written with no Persian. Every one is caught except
  one that is not a fault (an unescaped `<option>` built from the card's own constants). Earlier passes had survivors (the draft restore, the package-name check, drafts kept across feeders
  with equal stored values, the runner guard, the `updateUI` hook); each was a hole in the test and not in the page, and the test was strengthened for each.
- Existing suites with the change: `scripts/test_page_board_reports.mjs` 57 PASS, `scripts/test_page_z_timing.mjs` 39, `scripts/test_page_stop.mjs` 67,
  `scripts/test_page_journal.mjs` 383, `scripts/test_vcal_page.mjs` 433 (it also checks that every code given to `pageMotion` has a Persian name and that every way in is the wrapped shape; `fdhVisit` meets both), `scripts/test_cycle_data.ps1`
  208 checks; all with 0 failures.
- Full `scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`, pwsh 7.4.6 on Linux with node: 29 passed, 0 failed, 0 not run, exit 0 (the 28 of the previous merge
  and `scripts/test_teach_page.mjs`, which the runner finds by its name). The first run of this step's final tree had no failure. No Python file was touched, so the Python suites were not rerun.

**Not yet.**
- Nothing has run on the machine: no datagram or request went to any machine address, and every test used loopback or stubs. A real visit, a real jog and a real
  taught depth have not been done.
- No browser has run the card. The tests use a stand-in DOM, so the layout, the Persian text direction and the look at phone width are not seen.
- Windows PowerShell 5.1 has not run anything here (the suites ran under pwsh 7.4.6 on Linux); the page has no PowerShell part.
- The Persian wording of the card was not reviewed by a Persian reader.
- The executor does not exist: no code moves a nozzle to a taught feeder, depth or board point; `Get-PickDepth` and `Get-PlaceDepth` are still read by no route.
- The C6 focus data is not shown or used by the card; tips from focus wait for the server to hold both nozzles' bottom focus.
- Blow on, a measured Z height, racking detection, travel limits enforced by a controller or drive, and the effect of `106r` on a Z lift.

## 2026-10-22 (step 16, review) — «برو ببین» no longer says the gantry stopped on the first idle read; ▼ waits while a visit is pending; ▲ and ▲▲ are never held back by the card; a lost visit answer is treated as a move that may be under way; numbers are typed in text boxes; the server's Z-down gate is blind to a gantry move that has not begun (open for hamed)

**What changed.** `webui/index.html` (the card's block only), `scripts/test_teach_page.mjs` and `docs/CYCLE-DATA.md`. `webui-server.ps1` is untouched, deliberately (the two server follow-ups
below are for hamed). Two reviewers read step 16 through the safety lens; every finding was checked against the server code before it was changed.

**Found in review, and fixed on the page.**
1. **⚠ The visit's success sentence rested on a read the server says it does not trust.** The first version ended «برو ببین» on the first `/api/status` that read `moving === false`.
   `Test-GantryArrived` does not trust an idle read before the predicted time ("an axis can read idle before its move has begun"), and the status is a snapshot up to 1 s old
   (`snapshot_age_ms`), so the first idle read can be the one from before the move. The card now ends the wait only on a status that is idle **and** has the gantry counter on the point
   sent (within 0.01 mm; x/y in the status are rounded to 1 µm), and on every other end (the 30 s, a STOP, a Disarm, a disarmed machine) it gives no verdict and says what the last status
   read: moving, idle but away from the point (with the difference), or nothing. It still does not say the gantry arrived or that the camera is over the pocket; it says what the counter read.
2. **⚠ ▼ could be sent after a visit's request and before the move had begun.** `Get-NozzleZDownRefusal` reads `Test-AxesIdle` alone; while the axes read idle it passes. A visit is now
   PENDING from just before its request is sent until its wait ends, whatever the answer was, and the card's ▼ is refused meanwhile, with a sentence and a toast. It is also refused while
   another request of the card is unanswered. (A second layer only: the Heads tab's own ▼ has no such guard, and the server's gate is the first layer. See the first open item below.)
3. **⚠ ▲ and ▲▲ were held back by the card, and must not be.** The first version refused all three Z buttons during a 0201 plan, while a request was unanswered, for an odd Z step, and so
   on. A nozzle that cannot be lifted is the dangerous case, and the Heads tab's own ▲ (`jogNozZ`) and ▲▲ (`nozToTop`) have no such guard. The card now holds back **▼ only**; ▲ goes with
   any step and ▲▲ goes always, as the Heads tab's do, and the server's gates (armed, head reachable, STOP, busy window) still apply to both. This relaxes a guard of the first, uncommitted
   version of this step and no committed check; it is listed for hamed below because it is a choice about which way the card errs.
4. **⚠ A visit whose answer is lost or not understood.** The first version said "not sent" or an unclear sentence and stopped. A lost answer (the network, the browser, a STOP that aborted the
   request) or a non-JSON one does not say the datagram was not sent. The card now says it is not known whether the move was sent, that the gantry may be moving, to watch it and to press STOP or
   the E-stop if it must not move; it reads the files, stays pending and waits all the same, and its closing sentence says the answer was lost.
5. **A typed number the browser cannot read was taken for an empty box.** A browser's `<input type=number>` gives `value === ''` for text it cannot read, which the card read as "leave this
   field out" (the rest of the form is saved). The card now draws its numbers as text boxes (`inputmode="decimal"`, `dir="ltr"`, the server's range in the box's `title`), parses what was
   typed itself (Persian and Arabic digits are read, a comma is refused), and refuses the save naming the box. The check for `validity.badInput` stays as a second door.
6. **The Z readout.** The nozzle's height is shown from `z_heights` first (the figure the server last commanded), then from the busy window's own record, and says commanded, not measured.
7. **A record taught under another datum.** Every Set-Datum makes a new `datum_id` and the id is never cleared, but two datums that both came from the limit switches are one physical frame.
   A visit to a feeder whose record carries another datum is asked about first, naming both, unless both are from the switches; a change of the datum in force while a feeder is open redraws the
   chips. Nothing is blocked: the confirm is the page's, the server's own checks stay the server's.
8. **Smaller.** One request of the card at a time is now enforced (a write while a read or another write is unanswered, and «خواندن دوباره» during a write, are refused with a sentence; the first
   version said so and did not do it); a write's answer is never replaced by an older read; the Z timing confirm shows the figures in use now and calls a lower figure out with a ⚠; the comments
   above `fdhJog`, `fdhZTop` and the visit restate the standing residuals (and a test fails if the comment block directly above any of the three lacks one of the residuals: the single-channel E-stop that needs a person, EDM, the guard interlock, the travel limit, racking, the boards that acknowledge nothing, `106r`); the static 1 mm chip starts pressed, and both chip rows are
   marked on open; the feeder-number box is a text box with the numeric keypad.

**⚠ Open on the server, not built here (for hamed).** Both are recorded in `docs/CYCLE-DATA.md` ("Open for the server").
- **`/api/status` has no flag for a gantry move awaiting its read-back.** `Start-GantryMoveTo` sets `$script:gantryTarget`; the status carries `moving` (`-not Test-AxesIdle`) only, which can read idle before
  a move has begun. A `gantry_move_pending` field would let the page wait on the server's own judgement and end early on an off-target arrival. The page works around it with the counter.
- **⚠ `Get-NozzleZDownRefusal` does not refuse while `$script:gantryTarget` is set.** `Get-GantryReadyProblem` uses it to refuse a second gantry move; the Z-down gate does not. A Z-down sent (from the
  Heads tab, or from anything else that calls the route) between a gantry move's request and the first non-idle read is not refused by the server, and a nozzle goes down while the gantry is about to move.
  One line in the server and a test would close it; it changes step 13's gate, so it is not done in a page step. The card's ▼ guard is a second layer over it and the Heads tab has no layer at all.

**Decisions for hamed (not taken here).**
1. The server's Z-down gate refusing while a gantry move is awaited (second open item above): yes, and in which step? It is the first layer; the card's guard is not.
2. `gantry_move_pending` in `/api/status` (first open item): yes or no.
3. ▲ and ▲▲ on the card are never held back (as built now, matching the Heads tab), or held back during a 0201 plan as the first version did? The cost of holding them back is a nozzle that cannot be lifted from this card while a plan runs.
4. Decision 4 of the step 16 entry above is narrowed: the card's ▼ refuses a Z step of 0.5, 5 and 10 mm; its ▲ does not.

**Behaviour changes on the page, as a list.** Stricter: ▼ refused while a visit is pending, while a request of the card is unanswered, and (as before) during a 0201 plan and for an odd step; a visit under another datum asks first;
a refused number box stops the save. Looser: ▲ and ▲▲ are not held back by the card (above). Different: the visit's wait ends on idle and the counter on the point, not on the first idle; the numbers are text boxes.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or
drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief and a
depth the card shows is the depth the server commanded; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven. «برو ببین» and the nozzle's ▲ ▼ ▲▲ move the machine
under those conditions. A pending flag, a counter on the point and a refused ▼ are the page being careful about what it knows; none is a safety function. The counter on the point is not the camera over the pocket: a belt that slipped, a
motor that lost steps and a datum that is not the frame the feeder was taught in all leave the counter reading right.

**Tests.** `scripts/test_teach_page.mjs` now has 328 checks (265 before the review), 0 failures, about 0.5 s. New or rewritten: sections 4b and 7 (the visit), and 7b to 7g. The harness gained a number-box stand-in (a text it cannot read gives
`value === ''` with `validity.badInput`), a scripted status sequence (`world.script`) that advances only on `/api/status` reads, and `h.plant()` for typing into a box. They check: a scripted gantry that reads idle with the old counters, idle for good
away from the point, idle with the counter on the point but moving, moving for good, and idle on the point, each with the sentence and the pending flag it should give; the poll count (so a first idle is not enough); STOP, Disarm and a disarmed machine ending the wait with no verdict;
`waitUntilStopped` with its default arguments unchanged for the Heads tab's callers; ▼ refused while a visit is pending and sent after, ▲ and ▲▲ sent while a visit is pending, during a plan, with an unanswered request and at an odd step; a lost and an unreadable visit answer
(pending, "may be moving", waits, reads the files); the number boxes (a text the browser cannot read refuses the save and names the box; a comma is refused; Persian digits are read); the datum confirm (other datum asks and a refusal sends nothing; two switch_home
datums do not ask; a datum change redraws); one request at a time; the Z timing confirm text; the three residual comment blocks and the panel's warning. Mutation check on a copy outside the tree: 27 mutants of the page, every one caught (the wait ending on the first idle,
on the point without idle, no ▼ guard, the pending flag set after the answer, a lost visit not waited for, number boxes back to `type="number"`, the badInput door removed, the datum confirm removed or always asked, a write allowed during a read, ▲ held back, the step check on ▲,
a residual comment block without a word of the residuals, the STOP count not passed, a success sentence that claims arrival, `settled` ignored). One survivor of the first pass (the wait ending on the point without idle) was a hole in the test; a test was added for it and the mutant is now caught.
Existing suites with the change: `scripts/test_page_board_reports.mjs` 57, `scripts/test_page_z_timing.mjs` 39, `scripts/test_page_stop.mjs` 67, `scripts/test_page_journal.mjs` 383, `scripts/test_vcal_page.mjs` 433, all 0 failures. Full `scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`, pwsh 7.4.6 on Linux with node: 29 passed, 0 failed, 0 not run, exit 0. No Python file was touched, so the Python suites were not rerun.

**Not verified.** Windows PowerShell 5.1 has not run anything here, and nothing has run on the machine: no datagram or request went to any machine address, every test used loopback or stubs. No browser has run the card: text boxes with `inputmode` and the
Persian wording are checked by a stand-in DOM, not by eye or on a phone. The scripted gantry is the test's idea of what the status does around a move; the real status, the real counter and how long a real move reads as idle before it begins have not been measured. The 0.01 mm tolerance is a margin over the status's own rounding
(1 µm), not a measured following error. The server's Z-down gate was read, not exercised, in the situation of the second open item. The Persian wording of the new sentences was not reviewed by a Persian reader.

## 2026-10-22 (step 17) — a run plan is built by the page and checked by the server, which works out every gantry position and moves nothing; the soft limits it compares against live only in this host; a passing check says the inputs are consistent, not that a part will land where it should (open for hamed)

**What changed.** A new file, `cycle.ps1`, beside `webui-server.ps1`; one new route, `POST /api/run/check`; a card on the Runner tab; two shared test files. Detail in `docs/CYCLE.md`.
- **`cycle.ps1`** is dot-sourced by the server (`. (Join-Path $scriptDir 'cycle.ps1')`, behind a `Test-Path`). Defining its functions does no I/O. It holds the validator now and the executor in steps 18 to 22: `Test-RunPlan` (the facts it
  reads, then the pure `Test-RunPlanAgainst`), with 31 problem codes and 13 warning codes (the first build had 29; the review of the same day added two, see the entry below).
- **`POST /api/run/check`.** The page's plan in, `{ ok, problems, warnings, summary }` out. The summary holds every gantry position the server worked out: `G = X - top_link - off_n` for each pick, place and reject, from `nozzle-calibration.json` in the
  `nozzle_1` frame. **It starts no run, writes no file, sends no datagram to a board and issues no motion.** It reads: the three data files, the server's own variables, the head board's ping answer as the tick last heard it (it never pings; a stale answer is
  `head_unreachable`), and, through the gantry gate, two read-only `?IDLE(n)` queries to the ZMC. A plan that fails is an answer (HTTP 200, `ok: false`); a body that is not a plan is refused (`run_plan_body`). There is no way to start a run from this step.
- **The card** «بررسی برنامهٔ اجرا» (`#rplCard`, Runner tab). One button, no `data-motion`, no start button. It builds the plan from the job the page holds (`buildRunPlan`: board by board in the job's order, the fiducial correction in each placement's point and
  angle, bottom-side parts left out and listed, batches of distinct nozzles up to the batch size), POSTs it once through `serverFetch` (so STOP and Disarm abort it), and draws the server's answer in Persian by code (`RUN_FA`, 44 codes after the review, each with «what failed»
  and «what clears it»). The page works out no gantry position.
- **`Get-PlaceDepth`** is now a wrapper over the new `Get-PlaceDepthOnPlane`, so a plan's board surface is fitted once instead of once per placement. Its behaviour is the same (the step 15 tests are unchanged and pass).
- **Not changed.** Every route, every gate, the stop path, the Heads and feeder cards. `webui-server.ps1` gained the dot-source and the route; `webui/index.html` gained the block, the card, three refusal codes in `REFUSAL_CODE_FA` and `VCAL_CODE_FA`, and
  `datum_id` in the fiducial result.

**Why it touches safety.** The check puts a number on where a nozzle would be sent, and the executor of steps 18 to 22 will read the same functions. Four things the reader must not take from a green card:
- **A pass is consistency, not safety.** The check cannot see the board, the feeder, the nozzle or the carriage. It says the plan names feeders that are taught, nozzles that are fitted and homed, offsets that exist, and points inside the soft limits. It does not say
  the part will land on its pad. The card says so in the line under every verdict, and the verdict for a pass is worded «ورودی‌ها با هم سازگارند», not «ایمن».
- **The soft limits are a rule of this host.** `target_outside_limits` compares each gantry point with X 20..660 and Y 20..500, inclusive, on the value rounded to a micrometre. No controller and no drive enforces a travel limit, so a plan inside them is a plan inside
  the host's idea of the travel, relative to this session's datum. Nothing detects racking of Y1 against Y2 on a move the plan describes.
- **Every depth is commanded, not measured.** The head board acknowledges nothing; a pick or place depth in the answer is a depth that would be sent. `depth_over_max` compares it with `z_max_down_mm`, which is also a number in the host.
- **The head board's reachability is the tick's last ping.** A check made within five seconds of the head dropping out can pass `head_unreachable`. The executor's preflight (step 18) has to ask again at the moment of the run; the check does not stand in for it. The gantry
  board has no liveness check here at all: it acknowledges nothing. (After the review the check reads what the SERVER heard of it, a second announcement or a position stream gone quiet, in the modes that pick; see the entry below. That is still not an acknowledgement.)

**Open items, and decisions for hamed (not taken here).**
1. **A batch may cross from one board of a panel to the next on the server.** The page never builds such a batch (a batch ends at the end of a board), and the server's check allows it because the executor does not care which board a part is for. If a head must never carry a
   part from one board to the next (the board is clamped and unclamped between them), the check should refuse it: yes or no?
2. **The board origin carries no datum id.** The fiducial record, the feeders, the reject station and the board's touch points are compared with the datum in force (`fiducial_old_datum`, `taught_old_datum`); the board origin the page holds is not, so an origin taught
   under another datum is not flagged. A datum id on the origin is a change to the page's origin record. Yes or no, and in which step?
3. **`air_depth_unknown` is a warning in air mode.** In air mode the nozzle does not go down at the pick or the place, so a depth that cannot be worked out is a warning. The air-mode ops of step 18 hover a few millimetres above that depth; the executor cannot hover relative to a depth it
   does not have, and must decide what to do (refuse the placement, or hover from home). It is recorded here so that step 18 does not inherit the warning as if it were a pass.
4. **`part_check: on` is accepted by the shape and refused by the check** (`part_check_unavailable`) until step 22 builds the check. Production with the check off is a warning (`part_check_off`), as hamed decided; it is not a problem.
5. **`pump_not_commanded`** is a warning on every plan that picks: the cycle never switches the pump (hamed's decision), and the pump's state contradicts itself between two vendor buttons. The operator has to have the pump on by hand before a pick run.

**Behaviour changes, as a list.** Stricter: none (no existing route is touched). Looser: none. Different: the server loads one more file at start; one more route exists (read-only); `Get-PlaceDepth` is a wrapper. New refusals of the route, none of which starts or stops
anything: `run_plan_body`, `run_plan_unavailable`, `run_plan_failed`.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the
PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief and a depth in the answer is the depth that would be commanded; no software stop is proven to reach the head board's Z lifts or rotations,
and the effect of `106r` on a Z lift is unproven. The first real run happens only with hamed present and a hand on the E-stop. This step moves nothing, and nothing in it is a safety function.

**Tests.** `scripts/test_run_plan.ps1` (585 checks after the review, 0 failures, fa-IR culture; the first build had 355): one fixture per problem code in which that code alone fails, one per warning, a complete plan per mode, every computed position against a hand-checked `G = X - top_link - off_n`, the soft limits at their
edges and on the rounded value, the route (nothing sent, nothing written, each refusal by name, the head board's ping never asked), a one-placement plan, a plan of 1500 placements, and the plan the page builds (`scripts/fixtures/run_plan_page.json`) through the server's own parser and
validator. `scripts/test_run_page.mjs` (194 checks after the review, 0 failures; the first build had 171): `RUN_FA` against the code lists of `cycle.ps1`, the SHA-256 against known vectors and node's crypto, `buildRunPlan` (the order, the theta of a board 1 degree off, the flips, batches, bottom-side parts), the fixture,
and the booted card (one POST per press, nothing at boot, every kind of answer, escaping of everything that came from the server or the job, one at a time, STOP). Mutation checks on copies outside the tree: 38 mutants (20 of `cycle.ps1` and the route, 18 of the page) and every one is caught by a named check: the offset added instead of subtracted, `top_link` left out of Y, the limit made exclusive, no bottom-side problem, unknown plan keys accepted, no `part_check_unavailable`, the head always reachable, a repeated nozzle allowed in a batch, a position rounded to 2 decimals, the one-element list read through a function return (the bug the first version had), no `nozzle_unhomed`, the reject point without the nozzle's offset, no cap per code, the angle not taken the short way, `no_fiducials` inverted, the pick taken from the place point, the sha unchecked, no pump warning, no `plan_invalid`, the oversize body refused with another code; on the page: the theta not added, no nozzle rule in a batch, a bottom part kept, an argument or a sentence unescaped, a bare `fetch`, no busy guard, `pause_each` defaulting to false, `ok` taken as truthy, a job refused by the page sent anyway, a `data-motion` on the button, a code without its Persian entry, `part_check` sent as `on`, rounding to 2 decimals, a timer or a second route in the block, a wrong rotate in the SHA-256, the card's warning without EDM. Three things showed up in the first pass and were fixed: a mutant that survived (the oversize body refused with another code, a hole in the test, now covered through the route); a mutant that did not reproduce the bug it named (the one-element list, redone through a function return as the first version had it, and caught); and one caught only by the page throwing, which crashed the test instead of reporting (a press that throws is now a failure with a name). Two page mutants were equivalent or matched eleven places and were replaced. Existing suites with the change: `scripts/test_cycle_data.ps1` 208, `scripts/test_teach_page.mjs` 328, `scripts/test_page_board_reports.mjs` 57, `scripts/test_page_z_timing.mjs` 39, `scripts/test_page_stop.mjs` 67, `scripts/test_page_journal.mjs` 383, `scripts/test_vcal_page.mjs` 433, `scripts/test_server_start.ps1` and `scripts/test_main_loop_tick.ps1`, all 0 failures. Full
`scripts/run_ps_tests.ps1` under `flock /tmp/claude-0/ps-suite.lock`, pwsh 7.4.6 on Linux with node: 31 passed, 0 failed, 0 not run, exit 0 (29 before this step plus the two new tests). (The review of the same day touched `journal_store.py`; the entry below says which Python suites it reran.)

**Not verified.** Windows PowerShell 5.1 has not run anything here, and nothing has run on the machine: no datagram or request went to any machine address, the ZMC's `?IDLE` was a stub in every test, and the head board's ping answer was a variable. No browser has run the card: the page runs in a
vm against a stand-in DOM. The Persian wording of the 44 findings and the card was not reviewed by a Persian reader. The pure-JavaScript SHA-256 is checked against known vectors and node's own, not against a browser's. Whether the real status gate, the real calibration files and the real
feeders file of this machine give a plan that passes is not known: the fixtures are the tests' own idea of a taught machine.

## 2026-10-22 (step 17, review) — the run-plan check no longer syncs the machine, a STOP during a check is served at the next poll, and two gantry-board problems now block a pick run (open for hamed: whether a quiet board should block)

Two independent reviews of the step 17 build found the following. Each finding was checked against the code first; the ones that were real are fixed below, and the ones that were not are listed under "Not changed". The step 17 entry above is corrected in place where the review made a number or a sentence in it false (the code counts, the test counts, and "no Python file was touched").

**What changed, and why it touches safety.**
1. **The check no longer calls `Sync-Hardware-State`.** The first build ran one sync before the check, so that the answer was made from fresh state. A sync can carry out the lost-ZMC stop (`Enter-SafeState`) and clears the homing flag, which means a request that was described as "reads only" could stop an armed machine and change `homing_active`. It was also never needed: the tick (`Invoke-Supervision`, once a second while the machine is live) and `/api/status` keep the state. The check now reads state that is up to a second old. A ZMC that is lost while the machine is armed is reported by the check as `gantry_not_ready` and is handled by the tick, as it always was; the check does nothing about it. A test runs the route with a ZMC lost while armed and shows that no stop and no safe state is entered, no sync is made, and the machine state is exactly as it was; a structural test shows the route's own text names no sync, no safe state, no stop and no sender. The route comment, `cycle.ps1`'s header and `docs/CYCLE.md` were corrected: they had said the route "reads only" while calling a function that can stop the machine.
2. **A STOP during a check is served at the next poll, not after the check.** The check runs on the server's one main thread, the thread that carries out `RAPIDSTOP(2)` and `WDOG=0`. The second stop door (`Port + 1`) sends its board frames on its own thread whatever the main thread is doing, and that is unchanged, but a main-door STOP and the rest of the stop (the ZMC, the stop record) waited for the check to end. `Test-RunPlan` now takes a stop poll, a scriptblock; the server hands it `Test-RunPlanStopPoll`, which is `Test-StopRequested` reduced to one boolean (the question every long wait of the server asks, which also serves the second door, answers waiting requests as busy and a status poll with the state). The validator asks before it reads anything, once for every 50 placements while it reads them (the shape check) and again while it works through them, once after the shape check, and once before the batches check. A STOP that was carried out ends the check; the route refuses with the new code `run_plan_stopped`, sends no verdict, and the journal files it under a new cause `run_plan` (`CLASSIFIER_VERSION` 15; `docs/JOURNAL.md`). `$script:busyWhat` names the check meanwhile (`checking a run plan (nothing moves)`), restored in a `finally`, a throw included, so a request refused during the check says what holds the thread; the page words it in Persian. A poll that throws is not a stop: it is journalled and the check goes on, because the check reads and writes nothing. A request that is waiting while the check polls is answered as busy (a status poll is answered with the state), as it is during a homing wait; that is `Test-StopRequested`'s existing behaviour and is not changed.
   **What a poll cannot interrupt:** the JSON parse of the body, a file read, and a ZMC call (the gantry gate asks `?IDLE` twice, up to 1000 ms each when the ZMC hangs). **Measured here** (pwsh 7 on Linux, in the build sandbox, under load): 1500 placements gave a JSON parse of 8 to 12 ms, a shape check of 1.1 to 1.5 s, a whole check of about 2.1 s, and the longest gap between two polls 179 ms; 5000 placements (the largest accepted) gave 28 ms, 3.9 to 5.4 s, about 6.5 s, and a longest gap of 281 ms. Before the shape check polled, the longest gap for 5000 placements was 3.4 s, the shape check itself. **Windows PowerShell 5.1, the machine PC's shell, was not measured**; it is generally slower at this kind of loop, so these numbers are a floor. So a STOP now waits for the longest of: the work between two polls (tens to a few hundred milliseconds here), a ZMC call, a file read, the parse. It does not wait for the whole check.
3. **Two new blocking problems for the gantry board, in the modes that pick** (`pick_to_reject`, `production`; not `air`, which sends that board nothing): `gantry_board_restarted` (the board announced itself again after this session's init of it, so the parameter set its handshake pushes is gone; the server already refuses the feeder, pump, conveyor, clamp and rail routes on it, and a run plan that would use them now says so before it starts) and `gantry_board_silent` (its position stream, heard earlier this session, has been quiet for over a second). **The second is a decision, and it is hamed's.** Step 9 made a quiet stream a page chip only, with nothing refused on it, on purpose; blocking a pick run on it is stricter than that. It is what the SERVER heard, never an acknowledgement (the board acknowledges nothing), a board never heard this session is not flagged, and a stream can also go quiet when the board is fine and a cable or the listener is not. Blocking is the safer default for a run that picks from 80 feeders the host cannot see, but it can stop a good run: should it block, warn, or stay a chip?
4. **The reject drop depth is checked with and without a nozzle's tip delta.** The first build compared the taught depth with `z_max_down_mm` only, while a pick or place depth adds the nozzle's tip delta, and the drop depth does not say which nozzle it is referred to. A reject depth is now refused if EITHER reading goes past the limit (`depth_over_max`, `where: reject`, naming the nozzle and the delta). Stricter. Depths are still commanded, never measured.
5. **The page's package-name guess is conservative.** It took the first of five sizes found in a footprint name, so `R_01005_0402Metric` (imperial 01005, which is not a 0402) became `0402` and a part would have been set down with another package's thickness. A name is now mapped to a size only when exactly one nominal size is in it after KiCad's metric suffix is removed; an IPC-7351 name (`CAPC1608X55N`) and a name with two sizes are passed as written, and the server answers `package_thickness_unknown` (more often than before). This one is about a wrong Z depth, so it is stricter on purpose.
6. **References are compared exactly** (`R1` and `r1` on one board are two parts, as a CSV can hold both), so the same plan gets the same answer in pwsh 7 and Windows PowerShell 5.1, whose hashtables are otherwise case-insensitive. **A JSON list as the body is refused by its first character**, because pwsh 7 unrolls a one-element list into the object and Windows PowerShell 5.1 does not.
7. **On the page:** a check's answer is cleared when the job, the fiducial read or an option changes after it (a stale pass beside a changed job read as a pass for the new one); a `{who}` token names the part, feeder or station in the three findings that did not say which; the fix text of `gantry_not_ready` now says that a ZMC that does not answer is read as "axes moving", `calib_unreadable` says what to restore, `fiducial_old_datum` says it can warn when both datums came from the home switches, and `package_thickness_unknown` says how names are guessed; the card's colours are the page's tokens; and the block's header no longer says that STOP aborts the check (it aborts the page's wait; the server ends its side itself).

**Behaviour changes, as a list.** Stricter: two blocking problems in the pick modes (`gantry_board_restarted`, `gantry_board_silent`); the reject depth with the tip delta; package names passed as written more often; exact reference comparison; a JSON list refused. Looser: the check no longer carries out the lost-ZMC stop that a sync can run, and no longer clears the homing flag (the tick still does the first; nothing else cleared the second, and `homing_active` is now reported as the server holds it). Different: a STOP during a check is served at the next poll and the check refuses with `run_plan_stopped`; the route names itself in `busyWhat` while it runs; one new journal cause, `run_plan`; one new route refusal; the answer carries `stopped` (always `false` in one the route sends).

**Open items, and decisions for hamed (not taken here).**
1. **Should a quiet gantry board block a pick run (`gantry_board_silent`), warn, or stay a chip?** Written as a blocking problem for the reasons in item 3; one line of `cycle.ps1` and one of the page's table change it.
2. **`fiducial_old_datum` can over-warn.** The plan records only a datum id, so two datums that both came from the home switches (the same physical frame) still warn after a second Home. The fix text says so. A field for the datum's source would remove it, and would change the plan's schema; not done.
3. **Polling inside the parse, the file reads and the ZMC calls** is not built. The largest uninterruptible stretch left is a hung ZMC (two `?IDLE` reads, up to 1000 ms each, in the gantry gate). If that is too long for a STOP to wait, the gate's reads need the shorter timeout the homing waits use; that is a change to the gate, which other routes share, so it is not made here.

**Fixes the reviews suggested and this review did not take.** Lowering `max_placements` to a size that validates in well under a second (the polls reach the same end without refusing a large panel). Reading `homing_active` before the sync and passing it in (the sync is removed instead, so the flag is the server's own and the code is no longer dead). Taking the package from "an explicit package field of the job's component" (the page's component record has only `pkg`, the footprint name, and `val`, the value; there is no other field to take it from), so the guess was made conservative instead. A `HashSet[string]` for the references (an ordinal `Hashtable` does the same and keeps the key built the same way as before).

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief, a depth in the answer is one that would be commanded, and "heard" is not "acknowledged"; and no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven. A STOP that arrives during a check is served at the next poll, not instantly, and the second stop door is the only part that does not wait for this thread. This step moves nothing, and nothing in it is a safety function.

**Tests.** `scripts/test_run_plan.ps1` 585 checks, 0 failures, fa-IR culture: the stop poll (what counts as a stop; the real `Test-RunPlanStopPoll` returns exactly one boolean however noisy the stop path is, and a throw is not a stop; the poll count is `3 + 2 * floor(N / 50)` for 6, 1500 and 5000 placements; a STOP at the first, a middle and the last poll of both loops ends the check with no verdict and no further poll); the route (no sync, a ZMC lost while armed leaves the machine as it was, `busyWhat` named and restored, a throw included, `run_plan_stopped`); the gantry-board problems in the pick modes and not in `air`; the reject depth with the tip delta; exact references; the JSON-list bodies; and the soft limits at both ends of both axes for a pick, a place and a reject, for nozzles 1 and 4, exactly on the limit, 0.4 um over (accepted, it rounds to the limit), 0.6 um over and 5 mm over (refused): 96 cases. `scripts/test_run_page.mjs` 194 checks, 0 failures: the package-name rule, the stale-answer clearing (a job, a part moved, the mode, the batch size, the pause box, a fiducial read, and a change while the check is in flight), `run_plan_stopped`, the busy text, `{who}`, no hard-coded colour in the card. `scripts/test_journal_store.py` and `scripts/test_cycle_data.ps1` pin `CLASSIFIER_VERSION` 15 and the new cause. Mutation checks on copies outside the tree, each caught by a named check: the sync put back in the route, the stop poll's output not captured, the `busyWhat` restore removed, the shape check's poll removed, the stale-answer clearing disabled, the `{who}` token removed. Python: `test_journal_store.py`, `test_journal_service.py` and `test_evidence_archive.py` on python3 (3.13), python3.8 and the cv4env interpreter, all passing. The whole of `scripts/run_ps_tests.ps1` (every `scripts/test_*.ps1` and `scripts/test_*.mjs`, one process each, under the repository's lock so no two suites share the CPU), pwsh 7 on Linux with node: 31 passed, 0 failed, 0 not run, exit 0. The vision tests `test_vision_core.py` and `test_camera_v2.py` pass on the cv4env interpreter. None of this is the machine: Windows PowerShell 5.1 (32-bit) has not run any of it.

**Not verified.** Windows PowerShell 5.1 has not run anything here (its speed at the loops above, the behaviour of its `ConvertFrom-Json` and its hashtables are assumed from its documentation), and nothing has run on the machine: no datagram or request went to any machine address, the ZMC's `?IDLE` and `Test-StopRequested` were stubs, and the second stop door was not exercised. A STOP delivered to a real server during a real check has not been tried. No browser has run the card. The Persian wording of the new sentences was not reviewed by a Persian reader. The stop latency numbers above are from one Linux sandbox under load.


## 2026-10-22 (step 18) — the server has a cycle executor, stepped by the tick, that can move the machine through air-mode placements; nothing in this build can start it; a STOP that arrived while a Z move's gate was reading the ZMC no longer lets the Z frame follow it; the machine simulator that tests all of it is the author's model, not the machine (open for hamed)

The production-cycle plan's step 18. This is the first code in the repository that can issue a sequence of moves with no operator pressing a button for each one. **It cannot be started by anything in this build**: there is no run route (step 19), the page has no start control, a server that starts reads the checkpoint and starts nothing, and `scripts/test_cycle_sim.ps1` asserts that `webui-server.ps1` never calls `Start-Run`, `Resume-Run`, `Request-Pause` or `Abandon-Run`. The first real run happens only with hamed present and a hand on the E-stop.

**What changed, and why it touches safety.**
1. **The executor** (`cycle.ps1`, below `# === RUN EXECUTOR BEGIN`; `docs/CYCLE.md`, "The executor"). `Start-Run` checks the plan again with the executor's facts, runs the preflight, writes `run-plan.json` and `run-state.json` atomically and sends nothing. `Step-Run`, called at the end of `Invoke-MachineTick`, issues ops through the server's own primitives only (`Start-GantryMoveTo`, `Move-NozzleZ`, `Move-NozzleR`, and `Invoke-Stop` for a fault; a test asserts that these four are the only things the executor's code reaches hardware through). Every wait is a deadline asked again on the next tick: it never sleeps and never waits on an axis, and runs at most 8 ops or 5 ms per tick. **Air mode only**: for each placement the head goes to the feeder's pick point, lowers the nozzle to `hover_mm` above where it would pick (the validator's depth less the bite less hover) and raises it, turns R by the part's angle while it travels to the place point, lowers to hover above where it would place and raises, and turns R back. **No vacuum is switched, no feeder is stroked, the pump is not touched, no blow is sent**, and none of `10185q`, `10186k`, `10187q`, `101r`, `10188k`, `1025q`, `102w` is ever sent. `pick_to_reject` and `production` are refused (`run_mode_unavailable`).
2. **A fault is a stop.** A refusal by a primitive, an off-target arrival, a ZMC return code, a flag lost behind the run's back (armed, drives, datum, a datum of another frame), a head board that announced itself again, a position stream gone silent, a limit token, or any exception in a step is `Invoke-Stop` with the cause `cycle_fault`; the stop core's stage 0 (`Stop-ActiveRun`) only marks the run `stopped` in memory ahead of the first board frame. Nothing resumes a stopped or interrupted run in this build (step 21). A server restart loads a run that was going as `interrupted` and sends nothing.
3. **`Move-NozzleZ` asks the STOP gate once more, last.** The executor's STOP sweep (`scripts/test_cycle_sweeps.ps1`, the second door raised inside a primitive) found a defect that was already there: the Z DOWN gate reads `?IDLE` twice from the ZMC (up to a second each when it does not answer) while the second stop door runs on its own thread, so a STOP accepted during those reads had already sent the head board its `106r` when the function reached its send, and **the Z frame followed the STOP**. `Move-NozzleZ` now calls `Get-StopRefusal` again immediately before it builds the frame. This is stricter and only stricter; it applies to every caller (the Z routes, the bottom-camera route, the timing measurement). **What it does not close:** the instant between that check and the send, a MOVE or datagram already in flight when the door is raised, and a lift already moving. Only the E-stop closes those.
4. **A status poll no longer takes the full hardware sync while a run holds the machine** (`-and -not (Test-RunActive)` on the poll's one-second sync). The tick's supervision takes it once a second, so a lost ZMC is still found and still stops the machine; the poll just does not make ZMC calls in the middle of the executor's ops, and `snapshot_age_ms` says how old its answer is. Before the first sync has ever been taken the poll still runs it. No run can exist in this build, so nothing changes today.
5. **Limit tokens are counted.** `Add-BoardReportRecord` counts the gantry board's `x+ x- y+ y-` tokens (a count that is never reset); a run that sees the count rise stops (`limit_token`). The record it already wrote is unchanged.
6. **The journal** (`journal_store.py`, `docs/JOURNAL.md`, `CLASSIFIER_VERSION` 15 to 16): two registered kinds (`run.resumed`, `cycle.place`), and a `run.end` may say `stopped` or `interrupted`, which the store keeps as events and projects into no run row (a stopped run stays open there until it is abandoned). No cause is new: the executor's stop is `cycle_fault`. `cycle.place` means the placement's commands were SENT; its title says it is not confirmed.
7. **The machine simulator** (`scripts/sim/machine_sim.ps1`) and four tests that run the executor against it. See Tests.

**What a stop leaves, in numbers (the model's, printed and not asserted).** In the 32-op two-part run, a STOP by the second door after each op left a nozzle physically down five seconds later in 8 of 32 cases with `106r` ignored by the lifts and 8 of 32 with it freezing them where they are; the operator's STOP between ticks left one down in 12 of 35 cases (ignored) and 18 (freezing). The effect of `106r` on a Z lift is **unproven**; a stopped run may leave a nozzle down over the board, and the E-stop is the only stop known to reach all three controllers. Nothing in the executor raises a nozzle after a stop.

**Open items, and decisions for hamed (not taken here).**
1. **Should a software stop raise the nozzles?** After `106r` (whose effect is unproven) the stop core could send explicit Z-up frames. That is new motion on a stop, with its own failure modes (a Z frame after a STOP is exactly what item 3 above prevents), so it is not done. Until it is decided, a stopped run may leave a nozzle down.
2. **The first run's numbers are assumptions.** `hover_mm` 5, `pick_bite_mm` 0 and `place_press_mm` 0 are `assumed` defaults in `cycle.json`; the Z timing model is `assumed` (300 ms + 100 ms per mm) until hamed measures it; R is open loop at an assumed 17.778 steps per degree and is turned back by the steps it was turned, so its net is zero only if the lift obeyed. Check `hover_mm` against the board and the tallest part before the first run.
3. **Manual routes are not gated while a run holds the machine.** A jog, a Z move or a feeder stroke from the page during a run would be served. The busy allowlist is step 19's and must exist before any route can call `Start-Run`.
4. **A fault that arrives with the next tick is not seen by a run that ends in the same step.** A board's report (a head board that announced itself again, a limit token) is processed at the next tick; if only the final boundary (which sends nothing) is left, the run completes in the step the fault was injected in. The fault is seen on the next tick, with no run left to stop. The fault sweep requires this exactly.
5. **A STOP raised in that last step completes the run instead of stopping it.** The same step: `completed` with every placement done, then the stop core carries the stop out with no run to stop.
6. **`air_depth_unknown`** (step 17's open item 3): the executor does not descend where a depth could not be worked out.
7. **Resuming a stopped or interrupted run** (undoing `r_open`, deciding where a held part goes) is step 21's. Only a paused run resumes.

**Behaviour changes, as a list.** Stricter: `Move-NozzleZ` refuses a Z move when a STOP became pending after its gates passed. Looser: none. Different: the status poll does not take the full sync while a run holds the machine (no run can exist yet); the server reads `run-state.json` at start (and writes it back once as `interrupted` if a run was going); limit tokens are counted; `$machineState.run` and `/api/status` carry the run block (null when there has been no run); `Test-RunActive` can now be true (only the executor sets it); the journal registers two kinds and accepts two more end states.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs and `cycle.place` means commands sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven. The executor is not a safety function and adds none.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture in each file). The simulator test (`scripts/test_cycle_sim.ps1`) has 423 checks; the stop sweeps (`scripts/test_cycle_sweeps.ps1`, stride 2) 99; the pause, resume and abandon test (`scripts/test_cycle_pause.ps1`) 45; the fault test (`scripts/test_cycle_faultk.ps1`) 119; the new guards test (`scripts/test_cycle_guards.ps1`) 116; the run-plan validator test 587; the cycle-data test 208; the run page test 194. The full `scripts/run_ps_tests.ps1` run is 36 files passed, 0 failed, 0 not run. The journal store test (`scripts/test_journal_store.py`) passes on three interpreters (python 3.13 with 360 checks, python 3.8 with 359, and the project's other interpreter with 359). **What the new tests pin.** The guards test runs the executor against the simulator and compares the head board's datagrams for a four-part air run with the exact list the plan implies (twenty-two frames, from `00-1500A` and `001500A` to `00-3200d`, every Z frame and every R frame with its sign and its scale of 17.778 steps per degree, in order). It also pins: the STOP-class refusal is held for `hold_ms` (2 s) and then faults, neither at once nor never; the executor's own bound on an arrival nobody judged is 2 s past the move's deadline; the preflight is asked again between batches; a restart loads a running, pausing or paused run as interrupted and sends nothing; only the gantry board's limit words are counted; a resume is refused after a limit report at any time since the start; an R turn the run did not make is `r_changed` (a fault, or a refused resume); an R op passes the manual routes' gate, so a head board that stopped answering since the preflight is sent no R frame and no turn is recorded; the answer to a STOP carries a stopped run; a previous run's pending end is written out by `Start-Run`; an unreadable checkpoint is kept under a hash name, journalled, blocks the next run until abandoned, writes no `run.end`, and marks the next run `r_unknown`. The sweeps now fail, instead of skipping, when a STOP is lost (the run completes at a tick at or before the STOP's tick) and when the door never fires at a point inside the run. **Mutation check.** 30 mutants of `cycle.ps1` and `webui-server.ps1` (the quiet-machine branches, the R scale and sign, the STOP hold made zero, never, or ten times longer, the unconfirmed-arrival bound, the batch preflight, the restart state test, counting the head board's limit words, the limit baseline and the resume forgiving it, the air allowance, the start-up load, the run-block refresh, the `r_changed` test, the R gate, the pending-end flush, the unreadable copy, block, journal, uid-less end and `r_unknown`, the hover floor comparison) were each applied to a copy and run against the guards test, and each one made it fail; two mutants of the sweeps (a lost STOP let through; a door that never fires let through) make the sweeps fail too. The reviewer's 14 surviving mutants are killed by the new tests as well. A mutant of this kind shows the test would notice that one change; it is not a proof that the executor is right.

**Not verified.** Windows PowerShell 5.1 has not run anything here (its speed on the sweeps, which the runner stops after 300 s, is unknown), and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the model, and nothing in the build can start a run. The simulator is the author's reading of the same documents the server was written from; a green run says the executor does what it is written to do against that model, and measures nothing about the real machine, the real vendor firmware, the real lifts (whether `106r` stops or ignores them, and how long a lift really takes) or the real board.

## 2026-10-22 (step 18, review round 4) — a resume no longer forgives a limit report, an R turn the run did not make is a fault or a refused resume, the executor's R ops pass the manual routes' gate, the answer to a STOP says the run is stopped, and an unreadable checkpoint is kept and blocks the next run; one narrowed check is recorded for hamed to confirm

Round 4's review of the step 18 executor (`cycle.ps1`, below `# === RUN EXECUTOR BEGIN`) found six real defects and a set of untested guards. Nothing in this build can start a run, and nothing here changes that: there is still no run route, a server that starts still reads the checkpoint and starts nothing, and `scripts/test_cycle_sim.ps1` still asserts that `webui-server.ps1` never calls `Start-Run`, `Resume-Run`, `Request-Pause` or `Abandon-Run`. The first real run happens only with hamed present and a hand on the E-stop.

**What changed, and why it touches safety.**
1. **A resume forgives nothing.** The first version of `Resume-Run` took the limit count it found as the run's new baseline and journalled `limit_tokens_during_pause`, so a limit the gantry board reported while the run was paused was counted and then forgiven. A limit report means an axis reached an end switch, no controller or drive enforces a travel limit, and after one the ZMC's counted position and the datum are not to be trusted - while the resume issues an absolute move from those counters. The baseline (`limit0`) is now the figure read at the START and is never moved: a limit reported at any time since the start refuses the resume (`limit_token`), the run stays paused and nothing is sent. `run.resumed` no longer carries `limit_tokens_during_pause`. Stricter.
2. **R is open loop, and the run assumed nobody else turned it.** The run works in relative steps (`r_open`) on the assumption that a plan nozzle stands where it stood at the start. Nothing checked it, and manual routes are not gated while a run holds the machine (step 19 adds the busy allowlist), so a hand-made R turn during a run or while it was paused would put the next part at the wrong angle with nothing to say so. The watch now compares the server's count of the R steps it has sent each plan nozzle (`$machineState.r_steps`, kept by `Move-NozzleR`, which every R route goes through) with the count the run read at its start plus what the run has turned and not turned back; a difference stops the run (`r_changed`) or refuses the resume. **What it cannot see:** it reads what the SERVER sent. A nozzle turned by hand at the machine, an R frame from another PC, or a lift that did not obey is invisible, because R has no encoder and the vendor board acknowledges nothing. Stricter.
3. **The executor's R ops pass the manual routes' gate.** `r_turn` and `r_back` called `Move-NozzleR`, which carries the STOP gate alone, so a head board that stopped answering between the batch's preflight and the op was sent an R datagram into the void, and the run recorded the nozzle as turned (`r_open`, the busy window, `r_steps`). They now ask `Get-NozzleRGate` first (armed, the head board reachable, no STOP, nozzle fitted); a refusal is classified like any other (`head_unreachable`, `head_rebooted`, a held STOP), and the belief changes only when the datagram was allowed to leave. Stricter.
4. **The answer to a STOP said the run was still running.** `/api/stop` and the disarm send `$machineState` as it stands, and the run block in it was refreshed only by the next tick. The stop core's last stage (stage 3, after every board frame and `RAPIDSTOP(2)`) now refreshes the block (`Update-RunBlock`, memory only), so the page is not told `running` by the answer to the STOP that stopped the run. It adds nothing to the stop's frames or their order. Different, not stricter.
5. **An unreadable checkpoint was overwritten, and the evidence with it.** A `run-state.json` that could not be read at start was loaded as an interrupted run of no identity and left alone at load - and then overwritten by the next run's first checkpoint, taking with it the only record of which nozzles an earlier run may have left turned (`.bak` holds one generation). Now its bytes are kept once under a name of their own (`run-state.json.unreadable-<12 hex digits of the sha256>`, written by `Save-UnreadableDataCopy` in the server, never overwriting a copy, never throwing), the load is journalled (`config.file_unreadable`, with the copy's name), no run starts until the operator has looked at the nozzles and abandoned the placeholder (`run_state_unreadable`), abandoning it writes no `run.end` (the store refuses one without a `run_uid`), and the next run carries the warning `r_unknown`. Stricter.
6. **`Start-Run` writes the previous run's pending end out first.** A run a STOP ended has its `run.end` and final checkpoint written by the NEXT TICK; a `Start-Run` that came first replaced the run in memory and lost both. It now flushes the pending end (as `Abandon-Run` does) before anything else. Different.
7. **`air_hover_low`** (a warning): `hover_mm` under 1.0 mm. The air depth is the validator's depth less the allowance less the hover, and the depth is a belief of where the nozzle is; a hover that small leaves the nozzle at the board's surface on a belief.
8. **Tests that did not test.** The STOP-at-every-tick sweep skipped any run that ended `completed` (so a lost STOP passed); it now fails unless the run had already recorded its last placement, and the sweeps fail instead of skipping when the door never fires at a point inside the run. 14 of the reviewer's mutants of the executor had survived the tests; `scripts/test_cycle_guards.ps1` is written to kill them (see Tests).

**One check was narrowed, and is recorded here for hamed to confirm (not a decision taken for him).** `scripts/test_run_plan.ps1` asserted that `cycle.ps1` names no command that sends, moves, stops, sleeps or writes, and opens no socket and writes no file. Step 18 put the executor, which does move the machine (through four server primitives) and does write its two files, into the same file, so the builder re-scoped the rule to the VALIDATOR part (above the marker, which the test now asserts occurs exactly once). The same regex over the whole file - no socket, no ping, no `[System.IO.File]` write, delete, move or copy - is kept for all of `cycle.ps1` and passes, and `scripts/test_cycle_sim.ps1` (0) holds the executor to its own list (no sender, no socket, no sleep, no frame the cycle never sends, exactly four hardware commands). What the narrowing gives up: the executor may name `Write-Journal`, `Write-JsonAtomic` and `Invoke-Stop`, which the validator may not. That is the point of the executor, but it is a narrowed check, and the rule's owner is hamed.

**Open items, and decisions for hamed.** None new. Items 1 to 7 of the step 18 entry above stand unchanged (should a software stop raise the nozzles; the first run's numbers are assumptions; manual routes are not gated while a run holds the machine - which is why the watch now looks at the R count and the limit count; a fault that arrives with the next tick is not seen by a run that ends in the same step; a STOP raised in that last step completes the run; `air_depth_unknown`; resuming a stopped or interrupted run is step 21's).

**Behaviour changes, as a list.** Stricter: a resume is refused after any limit report since the start and after any R turn the run did not make; an R op passes the manual routes' gate; a run is refused while an unreadable checkpoint is unabandoned. Looser: none. Different: the run block is refreshed by the stop core's last stage; `Start-Run` writes a pending end out; an unreadable checkpoint's bytes are copied beside it; new codes: `r_changed` (a fault, and a refusal of a resume), `run_state_unreadable` (a refusal of `Start-Run`) and the warnings `air_hover_low` and `r_unknown`; `run.resumed` has no `limit_tokens_during_pause`; `config.file_unreadable` can carry `data.copy`.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs, `cycle.place` means commands sent, and `r_changed` reads what the server sent and nothing of the nozzle; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven. None of the changes above is a safety function, and none adds one.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture in each file). The simulator test (`scripts/test_cycle_sim.ps1`) has 423 checks; the stop sweeps (`scripts/test_cycle_sweeps.ps1`, stride 2) 99; the pause, resume and abandon test (`scripts/test_cycle_pause.ps1`) 45; the fault test (`scripts/test_cycle_faultk.ps1`) 119; the new guards test (`scripts/test_cycle_guards.ps1`) 116; the run-plan validator test 587; the cycle-data test 208; the run page test 194; and the full `scripts/run_ps_tests.ps1` run is 36 files passed, 0 failed, 0 not run. The journal store test (`scripts/test_journal_store.py`) passes on three interpreters (python 3.13 with 360 checks, python 3.8 with 359, and the project's cv4env interpreter with 359). **What the new tests pin.** The guards test sends a run through the simulator and compares the head board's datagrams with the exact list the plan implies (twenty-two frames for the two-placement plan: `00-1500A`, `001500A`, `00-469A`, `00469A`, `00-1465B`, ... `00-3200d`, in that order); it holds the STOP-class refusal for `hold_ms` and no longer, bounds the ops per step, refuses an R op the manual routes' gate would refuse, refuses a resume after a limit report or an R turn the run did not make, keeps an unreadable checkpoint's bytes under the hash name and blocks the next run, and checks that the answer to a STOP carries a stopped run. The sweeps now fail (not skip) when a STOP is lost, that is, when the run completes at a tick at or before the STOP's tick, and when the door never fires at a point inside the run. **Mutation check.** 31 mutants of `cycle.ps1` and `webui-server.ps1` (a baseline removed, a gate dropped, a hold shortened, a limit baseline moved on resume, a frame order swapped) were each run against the tests and all 31 are caught; 2 mutants of the sweeps (a lost STOP let through; a door that never fires let through) are caught too. The 14 mutants the reviewer found surviving are among those killed.

**Not verified.** Windows PowerShell 5.1 has not run anything here, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator, and nothing in the build can start a run. The simulator is the author's reading of the same documents the server was written from. The guards test pins what the executor does against that model (the exact datagrams, the holds and bounds, the refusals); it says nothing of the real lifts, the real R scale (17.778 steps per degree is assumed, and R is open loop), the real vendor firmware, or whether `106r` stops a lift.

## 2026-10-22 (step 19) — the machine can now be started on a run by one route and one button; while it runs every command but STOP, a disarm, a pause and the reads is refused; a console that goes quiet for 10 s pauses the run; the first real run is still hamed's, with a hand on the E-stop (open for hamed)

The production-cycle plan's step 19. **This is the step that makes the executor reachable.** Step 18 built it and nothing in the build could start it; from this step `POST /api/run/start` (one call of `Start-Run` in the server, asserted by a test) and the card «اجرای چرخه روی سرور» on the runner tab can. Nothing starts a run by itself: not the server's start, not the tick, not a restart, not a status poll, not a page that opens. The only mode that starts is `air` (no vacuum, no feeder stroke, no pump, no blow, the nozzle stopping at hover above where it would pick or place); `pick_to_reject` and `production` answer `run_mode_unavailable`. **The first real run of each mode happens only with hamed present and a hand on the E-stop**, and nothing in the build has ever run on the machine.

**What changed, and why it touches safety.**
1. **The run routes** (`webui-server.ps1`): `POST /api/run/start` (the plan as the body; a refusal carries the plan check's whole list), `/api/run/pause`, `/api/run/resume`, `/api/run/abandon`, `GET /api/run/status`. There is no run route that stops: a stop stays `Invoke-Stop`, reached by `/api/stop`, by the second stop door (`Port+1`, which never waits behind the main loop) and by `/api/arm?on=0` (so the launcher's window-close, a STOP and then a disarm, ends a run); its stage 0 marks the run `stopped` ahead of the first board frame, and the run's `why.code` is the stop's cause (`software_stop`, `sentinel_stop`, `operator_disarm`). A route that throws while a run holds the machine is a `cycle_fault` stop (the request loop's catch, written in plan step 7 and unreachable until now).
2. **The busy allowlist** (`Get-RunBusyRefusal`): closes step 18's open item 3. While a run is `running` or `pausing`, every request under `/api` that is not on the list is answered `run_busy` and does nothing; the list is `/api/stop`, `/api/arm` unless it arms, `/api/status`, `/api/run/*` and seven read-only reads. It is decided by path only, ignoring case and the verb, and a path on no list is refused, so a route added later is refused during a run until someone decides. **While the run is paused everything is allowed again** (hamed's plan), which is why the resume's watch compares the R count, the limit count, the datum and the nozzles' heights. Held back is only this server's own commands: a second program talking to the boards or the ZMC, or the vendor's software, is not stopped by it, and neither is the E-stop's absence.
3. **The console presence** (hamed's decision: default on, 10 s): a RUNNING run that has not heard `/api/status` (or `/api/run/status`) for 10 s of the server's clock is paused with the code `console_lost`. It is a **pause, not a stop**: it is honoured at the next boundary (a long placement is finished first), the drives and the datum are kept, and nothing is raised or lowered. The stamp is taken when a request is queued. The setting is `cycle.json` `console_presence_pause`; a run reads it at its start and the status and the card say when it is off, so it is never off silently. **It is not a safety function**: a page that polls says nothing about the machine or the person, a page that hangs with its timer alive still counts as present, a browser may throttle a hidden tab's timers (a false pause, in the safe direction), and a quiet console that is in fact looking at the machine pauses it too.
4. **The page card** (`webui/index.html`): the three modes, the batch (default 1), «بعد از هر قطعه مکث» (default on), then `jobProblems()`, the board marks, `buildRunPlan`, the server's check with its problems in Persian and a jump to the card that fixes each, one confirm that lists the warnings, and on the first run of a mode a second one, «اولین اجرای این حالت: دست روی E-Stop؟» - **a confirm, not a block**: a person can press OK without a hand on the E-stop, and nothing here knows. `first_run_done` in `cycle.json` is written by the server when a run of that mode completes; a stopped or abandoned first run leaves the page asking again. While a run is running or pausing the page polls every 250 ms, also in a hidden tab. The page's own self-moving routines (the 0201 plans, the browser route test) are refused on the page while a server run holds the machine, and the start is refused while one is going. The card carries the residuals in front of the operator at all times.
5. **The journal** (`journal_store.py`, `docs/JOURNAL.md`, `CLASSIFIER_VERSION` 16 to 17): two causes, `run_busy` and `run_refused`, for the new refusals (they would otherwise be classed as `refusal_other` or as the generic busy refusal), `config.changed` for the `first_run_done` write, and `console_lost` as a pause reason in `run.paused`.

**Open items, and decisions for hamed (not taken here).**
1. **Pause at a boundary is not a quick stop.** A pause (the operator's, or the console's) is honoured at the next boundary, and the run keeps moving until then. The only things that stop motion at once are the E-stop (the only stop known to reach all three controllers) and a software STOP, which sends the ZMC its `RAPIDSTOP(2)` and each board its stop datagrams; the boards acknowledge nothing, so what a STOP did to a lift is a belief.
2. **The 10 s is hamed's figure.** A page that closes or loses its network stops being heard after 10 s, then the run pauses at its next boundary. Whether 10 s is right for the speed of a placement is not measured (about 2 s of model time per placed part in the simulator, which measures nothing about the machine).
3. **Paused means everything is allowed**, including a jog, a Z move, a feeder stroke and a valve. The resume refuses what it can see changed (`limit_token`, `r_changed`, `datum_changed`, `nozzle_not_up`); it cannot see a nozzle's R moved and moved back, a vacuum left on, or a part dropped.
4. **Step 18's open items 1, 2 and 4 to 7 stand unchanged** (should a software stop raise the nozzles; the first run's numbers are assumptions; a fault that arrives with the next tick; a STOP in the last step completes the run; `air_depth_unknown`; resuming a stopped run is step 21's). Item 3 is closed by the allowlist above, with the exceptions in item 3 here.
5. **The two modes the page offers and the server refuses.** (First version: the operator was asked the confirms first, then told the mode was not built. Corrected 2026-10-22, see the review entry at the end of this log: the page reads which modes the server runs and greys the others out, and a start for a mode the server does not run, or for which the server cannot be asked, is refused before the board marks are read and before any confirm.)

**Behaviour changes, as a list.** Stricter: during a running or pausing run, every `/api` request not on the list is refused (`run_busy`); an arm during a run is refused; the page refuses its own routines while the server's run holds the machine. Looser: none (no check, interlock or test was removed or weakened). Different: a run can now be started by `POST /api/run/start`; a quiet console pauses a running run; the run block is in `/api/status` and `/api/run/status`; `Send-Refusal` takes a code and extra fields; `cycle.json` `first_run_done` is written by the server.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs and `cycle.place` means commands sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down. Nothing in this step is a safety function, and none adds one: the busy gate, the presence pause, the confirms and the disabled buttons stop nothing.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture). The new `scripts/test_cycle_http.ps1` runs the server's REAL main request loop on a real `HttpListener` on a private loopback port with the real route handlers, stop core, second-door functions and executor, on the simulator's clock, with a client in a runspace of its own (130 checks when written, 168 after the review entry at the end of this log): nothing starts by itself; a start, a pause, a resume and the end over HTTP; the busy allowlist while running, pausing and paused (40 refused routes with no frame sent by any, the reads that are answered, the same jog refused while running and allowed once paused); a STOP under a poll storm of one status request every 30 ms, with the head board's `106r`, the gantry board's stop and the ZMC's `RAPIDSTOP(2)` within 100 ms of this computer's clock; the second stop door and a disarm each ending the run through the one stop core; the console-presence pause (no poll for 10 s of model time pauses it and nothing is stopped; a poll every 7.5 s never does; with the setting off the status says so; a resume starts the 10 s again); and bad plans (not JSON, an empty body, a plan the check refuses with the check's whole list, a mode not built, a pause or resume or abandon with no run, a disarmed start) with no file written. The simulator test (`scripts/test_cycle_sim.ps1`, 444 checks when written, 520 after the review) gains section 11, the presence check branch by branch on the model's clock (a pause asked for at 10 s of silence and not before, honoured at a boundary with nothing stopped, not asked twice, re-armed by a resume, kept off by a poll every 7.5 s, off with the setting and said to be off, an operator's pause keeping its own reason), and pins that a completed run's only change to `cycle.json` is `first_run_done`; the model's console polls on every tick in every other run, because the presence check would otherwise pause any run of more than 10 s of model time. **Existing tests were changed for this step, and the first version of this entry said four and was wrong (corrected 2026-10-22, see the review entry at the end of this log); none was loosened, and each change is listed.** `scripts/test_cycle_data.ps1`: the classifier pin moved from 16 to 17. `scripts/test_journal_store.py`: the same pin in two places, and the list of kinds the executor writes gained `config.changed` (the first-run record), with the category check excusing it as the config's. `scripts/test_event_log.ps1`, `scripts/test_safe_state_output.ps1` and `scripts/test_stop_first.ps1`, which extract the request queue's functions: the lists gained `Test-IsConsolePoll` and `Get-MonoMs` (and, after the review, `Test-IsApiPath`), because `Add-WaitingRequest` now calls them. `scripts/test_cycle_sim.ps1`: five checks that were true of step 18 and false of step 19 by design were replaced by their step-19 form (section 0: "the server never calls `Start-Run`, `Resume-Run`, `Request-Pause` or `Abandon-Run`" is now "each is called in its own route and nowhere else, `Start-Run` once", and "neither the server nor the page has a run route" is now "the server defines each run route exactly once and the page names the start route once"; section 3: "nothing else was journaled" now allows exactly one `config.changed` that says the first air run is recorded, and the `run.start` hash of `cycle.json` is compared with the file as it was before the run, since a completed run records `first_run_done` in it; and a new check pins that the run's only change to `cycle.json` is that flag). `scripts/test_vcal_page.mjs`: a stand-in for the page's `prdRunHeld()`, a block that requires the vision calibration's plate and tip-grid routines to refuse, and send nothing to the camera service, while a server run holds the machine, and `prdStart()` in the list of routines that must refuse. `scripts/test_run_page.mjs` (a step 17 file): two checks of which names of the run-plan block code outside it uses now leave the new run block out of the "outside" set, and are as strict as before for the rest of the page. `scripts/sim/machine_sim.ps1` gained `$script:simConsoleOn`. The run page test (`scripts/test_run_page.mjs`, 315 checks when written, 334 after the review) covers the card, every refusal in Persian under its code against the executor's own code lists, the start order and the two confirms, the 250 ms poll with its in-flight guard, and the page's refusals during a run; `scripts/test_vcal_page.mjs` and the journal store test cover the VCAL executor's clean abort on `run_busy` and the new causes. **Mutation check.** Removing the busy gate, the presence limit and the stop core's call of `Stop-ActiveRun`, and removing page guards, were each run against the tests and each is caught.

**Not verified.** Windows PowerShell 5.1 has not run anything here, no real browser has loaded the page, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator, and no test starts a run except against the model. The 100 ms bound on the STOP is this computer talking to a model; the real loop's latency on Windows, with a real ZMC call in front of it, is not measured. The Persian wording has not been read by a native reader.

## 2026-10-22 (step 19, review) — a request to an upper-case `/API/...` path no longer slips past the origin check, a resume refuses a data file changed while the run was paused, two allowed reads stop touching the machine's files and the ZMC while a run steps, the page asks which modes the server runs before it moves anything, and the presence is worded as a liveness hint (open for hamed: whether only the page's own poll should count as the console, and whether the plan check should be refused while a run runs)

The review of production-cycle plan step 19 (two reviewers, one reading for safety and one for tests). Every finding was checked against the code and the real ones are fixed; the two that were not taken as asked are said below. **None of the changes adds a safety function**, and no check, interlock or test was removed or loosened.

**What changed, and why it touches safety.**
1. **The `/api` prefix was tested case-sensitively in three places while the routes ignore case.** The server's routes compare a path with `-eq`, which ignores case, so `/API/run/start` reached the start handler; the origin check (`Test-IsForbiddenRequest`) tested `StartsWith("/api/")`, which does not. A request to `/API/RUN/START` from another origin skipped the cross-origin refusal; with the old prefix test, one **started a run** in the HTTP test. That hole in the origin check predates step 19 (any upper-case `/API/...` route skipped it), and step 19 made it matter. The same case-sensitive prefix was in the busy gate's `/api/run/` allowance and the request queue's read-only test. `Test-IsApiPath` (an ordinal-ignore-case prefix test, null-safe, no I/O) now decides it in all three, and a test fails on any case-sensitive prefix test of an `/api` path in the server. ⚠ This closes a gap in a check that stops **a page on another site** from driving the machine; it does not make the page's own origin trustworthy, and a program on this computer sets any header it likes.
2. **A resume refuses a data file changed while the run was paused** (`run_files_changed`). While a run is paused everything is allowed (hamed's plan), including teaching a feeder or changing a nozzle's offset; the run keeps every position, depth and setting it computed at its start and would carry on with the old figures while the operator believed the new ones were in use. `Start-Run` now records the sha256 of `feeders.json`, `cycle.json` and `nozzle-calibration.json`, and a resume compares them: a file that differs, or cannot be read, refuses the resume and names the file. The way on is to put the file back or to end the run. It is checked at a resume only (it reads three files); a run with no record of its files is not judged. The Persian text is on the page under the same code, and the executor's code list holds it, so the node test that requires a Persian entry for every code covers it.
3. **Two reads on the busy allowlist now keep to "read-only" while a run steps.** `/api/calibration/get` used to re-express an old-frame calibration file and write it (with a `.bak` and a legacy copy), and seed a missing file, in the middle of a run; while a run is running or pausing it answers the same and writes nothing, and the next read after the run, or while paused, writes it. `/api/run/check` (allowed under `/api/run/`) asked the ZMC for the gantry's idle flags on the one thread that steps the run, up to a second each when the ZMC does not answer, so a check pressed in the middle of a run could hold the next step boundary and the presence check; while a run steps its facts make no ZMC read. ⚠ **`/api/run/check` was not refused while busy**, as one reviewer asked: an existing test requires it to be served, refusing it would not make it a check this state could answer, and the part that was a hazard (the ZMC read) is gone. It keeps every condition it had.
4. **The page asks which modes the server runs before it moves anything** (`GET /api/run/status`, which now carries `modes_built`). The first version read the board marks first, which moves the gantry and the camera, and only then learned from the server that `pick_to_reject` and `production` are not built. Now: `jobProblems()`, then the modes read, then the marks. A mode the server does not run is refused with the words of `run_mode_unavailable`; a read that fails or is not that shape **refuses the start (fails closed)** rather than guessing. The two modes are greyed out on the card with a note. The start's order is otherwise the plan's.
5. **Wording that was wrong or incomplete.** A console-lost pause that is still `pausing` said the run had paused; it now says the run stops after the current part and **is still moving until then, and nothing has been stopped** (the STOP button is the fast way). The presence line no longer draws `silent_ms`, and the presence is described as what it is: the server stamps any request to `/api/status` or `/api/run/status` when it is queued, so **a second tab, a script or a monitoring page keeps a run "present"**; it is a liveness hint that a console is being served, not proof that a person is at the machine. A request from another origin is refused before it is queued and never counts.
6. **Status and bookkeeping.** `pause_requested` is true only for a running or pausing run (a finished run no longer reports a pause pending), `Complete-Run` clears the request, a pause that is over resets `pause_reason`, and `Set-RunFirstDone` refuses to replace a `cycle.json` it cannot read and says why (once a minute, as a failed write is). The status block is still built from memory.

**Open for hamed (decisions not taken here).**
1. **Should any caller's poll count as the console?** As built a poll from any source keeps a run present. A token that only the production card holds would make the presence about that card, and is one more thing to keep honest. Not built; the wording says what it is.
2. **Should `/api/run/check` be refused while a run runs?** As built it is served (it answers `run_active` at its first line), makes no ZMC read, and an existing test requires that it be served. Refusing it is a one-line change in the allowlist and a changed test.
3. Step 19's items 1 to 4 and step 18's open items stand unchanged.

**Behaviour changes, as a list.** Stricter: a request to an upper-case or mixed-case `/api` path from another origin is refused like the lower-case one (it was not); the busy gate and the read-only test treat every case of `/api` alike; a resume is refused when `feeders.json`, `cycle.json` or `nozzle-calibration.json` differs from the run's start (`run_files_changed`); the page refuses a start for a mode the server does not run, or when it cannot ask, before it reads the board marks. Looser: none. Different: `/api/calibration/get` writes no file while a run steps; the plan check makes no ZMC read while a run steps; `GET /api/run/status` carries `modes_built`; `pause_requested` and `pause_reason` as above; the page's presence and pausing wording; `cycle.json`'s `first_run_done` is not written when the file cannot be read.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle and a vacuum are beliefs and `cycle.place` means commands sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down. The origin check, the busy gate, the files check, the presence pause and the greyed-out buttons stop nothing, and none of them is a safety function.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture). New: `scripts/test_run_busy_allowlist.ps1` (84 checks, no listener): the server's source is parsed, every `$urlPath` route is found by the parser and must be on the refused matrix or the read list (a route added later fails until someone decides it), 73 routes are run through the gate while running and pausing in three spellings and in every other state, the prefix test is run in the invariant, fa-IR and tr-TR cultures with look-alikes, and the queue, origin and stamp functions are run with a fake request. `scripts/test_cycle_http.ps1` grew from 130 to 168 checks (scenarios `origin`, `stoppoll` and `calread`); `scripts/test_cycle_sim.ps1` from 444 to 520 (section 12: the first-run record on every kind of ending and when it cannot be made, the console-lost branches of the pause and the resume, a finished run's pause request, the resume's check of the three data files, and the plan check's no-ZMC-read while a run steps); `scripts/test_run_page.mjs` from 315 to 334 (the modes read and its fail-closed branches, the order of the start's reads, the greyed-out options, the pausing wording, the `run_files_changed` text). The full `scripts/run_ps_tests.ps1` run is 38 files passed, 0 failed, 0 not run; the journal store, journal service and evidence archive tests pass on python 3.13, the project's cv4env interpreter and python 3.8 (the camera and vision tests on the two interpreters that have cv2). **Mutation check.** Six mutants of the server for the allowlist test (a case-sensitive `Test-IsApiPath`, the origin check back on `StartsWith("/api/")`, the `/api/run/` allowance case-sensitive, `/api/jog` on the read list, the gate asked on POST only, a new use of `$urlPath` on no list), three for the HTTP scenarios and five for the page were each caught. **Existing tests changed in this round:** the function lists of `test_event_log.ps1`, `test_safe_state_output.ps1` and `test_stop_first.ps1` gained `Test-IsApiPath`; `test_event_log.ps1` finds the main loop's origin check by its text, which is now `Test-IsApiPath $urlPath` where it was `$urlPath.StartsWith("/api/")` (still an exact match, so a loop that went back to the old test is not found and the check fails; the file failed after the origin check was changed until its finder followed it); and, in the first version of step 19's own page test, the checks that counted the requests of a start with board marks now expect the one added GET (the modes read) before the marks, because the order of the start changed. Nothing else was changed, and the full list of what step 19 changed in files that existed before it is in the step 19 entry above (corrected).

**Not verified.** Windows PowerShell 5.1 has not run anything here, no real browser has loaded the page, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator, and no test starts a run except against the model. The `stoppoll` scenario stubs the stop poll, so a real second-door STOP arriving during a delayed ZMC read inside a plan check is not exercised. The cross-origin tests use headers a test sets; a real browser's `Origin` and `Sec-Fetch-Site` were not seen. The 100 ms bounds are this computer talking to a model. The Persian wording has not been read by a native reader.

## 2026-10-22 (step 20) — the cycle executor now commands feeder strokes, vacuum valves and a Z move onto a feeder, and a second mode, `pick_to_reject`, can be started by the same route and button; a STOP leaves a held part held; a completed pick run switches the lower lamp off; every one of these is a command, never a fact (open for hamed)

The production-cycle plan's step 20, "Picks: feeder strokes, vacuum, and the pick-to-reject mode". Steps 18 and 19 built the executor and made it reachable for `air`, the mode that sends no vacuum and no feeder frame and stops the nozzle at hover. **This step lets the executor do the things air mode never did**: ask a feeder for a stroke, open and close a nozzle's vacuum valve, put a nozzle down onto a feeder, carry a part, and let it go over the reject station. `POST /api/run/start` and the card now start `pick_to_reject` as well as `air`; `production` still answers `run_mode_unavailable` (step 21). Nothing starts a run by itself: not the server's start, not the tick, not a restart, not a status poll, not a page that opens. **The first real run of the mode happens only with hamed present, a hand on the E-stop, and the vacuum pump started by him** (the cycle never switches the pump), and nothing in this build has ever run on the machine.

**What changed, and why it touches safety.**
1. **The executor reaches the hardware through nine primitives, where it reached four.** Step 18 allowed `Start-GantryMoveTo`, `Move-NozzleZ`, `Move-NozzleR` and `Invoke-Stop` (through `Stop-RunFault`) and had a test that named five functions it must never call. Step 20 adds `Set-NozzleVacuum`, `Start-BlowPair`, `End-BlowPair`, `Add-FeederStroke` and `Set-Lamp`. Each is called from one place (the vacuum twice, `Invoke-RunOp` for on and for off; the stroke only inside `Add-CycleFeederStroke`, which only `Invoke-RunOp` calls; the lamp only inside `Set-RunLowerLampOff`, which only `Complete-Run` calls), and a test pins each call site by its text. A second test reads the server's call graph and requires that the executor's reach into `Send-Head-Udp`, `Send-Gantry-Udp` and `Zmc-Exec` is exactly these nine and `Test-AxesIdle`. ⚠ **The old check was a list of five forbidden names; the new one is a list of nine allowed names and the sites they may be called from, so a tenth reach, or a known one from a new place, fails a test.** The pump is not among them and the test fails on any pump frame name, including `10188q`.
2. **The overlap rule, which keeps a feeder stroke and a nozzle apart, now runs for real, and every half of it rests on a belief.** A feeder stroke (`01<n>k`, `01<n>q`, `01<n>k`) is asked for as the gantry leaves for the feeder, and `Add-CycleFeederStroke` refuses (`feeder_nozzle_down`, nothing sent) while any nozzle is **believed** down (the same gate and the same inferred clearance, `z_travel_clear_mm` 10 mm, as the manual routes). A `z_down` waits while a stroke is queued, then faults `feeder_not_at_rest` after `feeder_queue_wait_ms` (3 s). `waitfeed` holds the descent back until the feeder has been at rest for its taught `tape_settle_ms`, measured from **the moment the stroke's last frame left this PC** (the feeder worker's `restAt`), and faults `feeder_not_at_rest` after the stroke's own two gaps plus `feeder_grace_ms` (2 s). The batch preflight, which now runs before the first op of every batch, refuses a nozzle not up (`nozzle_not_up`), a stroke still queued (`feeder_busy`) and a gantry board that restarted (`gantry_board_restarted`). ⚠ **The one fact in all of this is when a datagram left this computer.** That a feeder moved, that it finished, that a nozzle is up, that a lift obeyed a `Z` frame: the vendor boards acknowledge nothing, so each is a belief. **A lost or ignored Z-up datagram leaves a nozzle physically down while the server believes it up, and the next stroke is then asked for with a nozzle inside the feeder; no check in this build can see it.** The simulator's monitors watch the PHYSICAL state, which is how the tests find the cases; the machine has no such monitor. The 2 s and the 3 s are this build's figures, not measured, and `tape_settle_ms` is as taught.
3. **A STOP leaves the vacuum as it is, so a part stays on its nozzle.** The stop core closes no vacuum valve and never did; for an air run that was nothing, and for a pick run it means a nozzle that holds a part keeps holding it. The status, the checkpoint and `run.end` name the held nozzles (`held`), and the page says so in plain words in the stop wording. The executor adds one decision: **a `vacuum_off` op is held back (nothing sent) while a STOP is pending**, because the STOP sweep found that in the instant between the second door accepting a stop and the tick that carries it out, a `vacuum_off` could drop a held part at the reject station. The server's own `Send-VacuumFrame` refuses an OPEN under a stop and lets a CLOSE through (a stop must be able to close things), which is why this is the executor's decision. ⚠ **Whether the E-stop cuts the vacuum pump, and what a held part does when it does, is recorded nowhere in this repo.** A part that falls when the vacuum goes is a part dropped wherever the nozzle was.
4. **A stop mid-stroke leaves the feeder at rest, a stop mid-blow closes the pair, and neither is a proof.** The stop core sends the rest frame `01<n>k` to every feeder with queued frames and halts the worker (`k` is the feeder's rest state **for now**, hamed 2026-10-21), and does not set `restAt` for a cut stroke. It closes an open blow pair. ⚠ **The stop core does not update the server's `machineState.valves` belief for a blow it closes** (`b_<n>` stays true): it sends the closing frame and forgets the nozzle, and the belief is stale afterwards. That is **older than this step** (`webui-server.ps1` is not changed here beyond two comment lines); the new test prints it as a note and does not assert it, so it is on the record and not hidden. It matters only if a blow is ever enabled, which nothing here can do (item 6).
5. **The lower lamp is switched off at the end of a completed pick run** (`10190k` to the gantry board, `Set-Lamp 'lower' $false`, from `Complete-Run` only, in a pick mode only). The plan says "at the end of a run"; an air run sends no gantry-board frame (its list of frames is pinned by the tests) and a run a stop ended sends nothing after its stop, so the lamp is switched off by **a run that completes**. An OFF is never refused by the STOP gate, a refused or lost OFF does not fail the run (a lamp is not a safety device) and `run.end` says `lamp_off: sent` or `refused` (the review round entry below adds `skipped_stop`, for a run that completes under a pending STOP). A stopped run, a faulted run and an abandoned run leave the lamp as it was.
6. **The blow cannot be reached.** `cycle.json` `blow.enabled` is refused on read while the blow valve's polarity is unproven (the vendor's pair is `k` then `q`, backwards for a puff under `q` = on; `docs/udp-protocol.md` section 10.30). The blow ops (`blow_on`, `wait_blow`, `blow_off`) are built, and the test that a stop mid-blow closes the valve reaches them only by wrapping `Get-RunPlanFacts`, which no route or file can do. **No run of any mode sends a blow, and none sends `10<t>Q`**: the blow time is the host-side gap of the pair only, and the board's copy of it is never set by a run, so the host and the board still disagree by whatever the board holds.
7. **The pump is never switched.** The plan check's `pump_not_commanded` warning applies to this mode and is shown with the confirm. The vendor's own two buttons send `10188q` and `10188k` for the same thing, so its polarity is unproven too, and the executor's code may not contain either frame. ⚠ A run that opens a vacuum valve with the pump not started picks nothing and reports `held` and `test_reject` all the same, because nothing senses a part.
8. **One nozzle at a time.** The plan's ops are per placement and the vendor's pick is a burst of up to twelve frames. This build picks, carries and drops one part per placement, so at most one nozzle holds a part and the overlap rule has one nozzle to reason about. It is slower than the vendor's burst and a decision for after the first real pick run, not an inheritance. R is never turned, and no place point is visited: the head goes to the feeder and then to the reject station, and a part never goes near a board.
9. **The drop depth is the depth as taught.** The tip delta is not added at the reject station, the plan check refuses a station whose depth exceeds `z_max` with or without the delta, and the pick depth is the feeder's depth plus the nozzle's tip delta plus the pick bite. ⚠ A reject depth the operator taught is a commanded Z, not a measured one, and a nozzle that is physically lower than its belief goes lower than that.
10. **`advance_after_pick` is a new warning.** A feeder whose `feeders.json` `advance` is `after_pick` is not stroked before its first pick, so the first part is the one the tape already presents, which nothing sees. The page lists the feeders and the confirm carries the warning.
11. **The page** (`webui/index.html`) enables the second mode when `modes_built` says the server runs it, shows the held nozzles and the beliefs (`vacuum: commanded`, `feeders: commanded`) for a pick run, says what a stop leaves, adds to the start's confirm a paragraph for this mode (the machine strokes feeders, opens and closes vacuum valves, takes parts and lets them go at the reject station, no part goes to a board, and **the program does not start the pump, so the operator starts it first**), asks the first run of the mode the same second confirm as air (a hand on the E-stop), and carries the new fault, refusal and warning codes in Persian under their codes. **A confirm is a question to a person, not a block, and nothing in the page knows whether the pump is on or a hand is on the E-stop.**

**Open items, and decisions for hamed (not taken here).**
1. **Whether the E-stop cuts the vacuum pump, and what a held part does then.** Not recorded. A STOP leaves the vacuum valves as they were, so with the pump running a held part stays on its nozzle at whatever height the lift was at.
2. **Whether a software STOP should drop a held part, or raise a nozzle.** As built it does neither (it raises nothing, as step 18 decided, and closes no vacuum); the effect of `106r` on a Z lift is still unproven, and the STOP sweep prints what it would do under two models of that board (below). Dropping a part where a nozzle stopped is the other bad outcome.
3. **The pump's polarity and the blow's polarity**, which keep the cycle from switching the pump and keep the blow out of reach. Each is one measurement or one line of the vendor's IL.
4. **The overlap rule's bounds.** `feeder_grace_ms` 2000 and `feeder_queue_wait_ms` 3000 are this build's figures; a real feeder's stroke time and a real worker's latency are not measured.
5. **Whether `vacuum_off` held under a pending STOP is the right call** (item 3 above), and whether a held part should be reported as a fault rather than a status line. It is a status line and a `held` field today.
6. **Steps 18 and 19's open items stand unchanged**, and this step does not touch resuming a stopped run or deciding where a held part goes after a stop, which is step 21's.

**Behaviour changes, as a list.** Stricter: the executor's reach into the hardware is a pinned list of nine primitives and their call sites, checked by two tests, where it was a list of five forbidden names; a batch's preflight runs before its first op; `pick_to_reject` refuses to start without a taught reject station, a known feeder depth and a known feeder kind (the plan check's problems `reject_not_taught`, `feeder_depth_unknown` and `feeder_kind_unknown`, carried by the refusal `run_check_failed`); a `vacuum_off` is held back under a pending STOP; a stroke is refused while a nozzle is believed down; a descent waits for the settle. Looser: none. No check, interlock or test was removed or weakened. Different: `modes_built` is `air,pick_to_reject`; a pick run commands feeder strokes, vacuum, Z onto a feeder and a lamp OFF at its end; the checkpoint, the status and `run.end` carry `held`, and `run.end` alone carries `lamp_off` (**corrected in the review round entry below**: this sentence first said the checkpoint and the status carry `lamp_off` too, and they do not); the executor has five new fault codes (`feeder_busy`, `feeder_nozzle_down`, `feeder_not_at_rest`, `gantry_unreachable`, `vacuum_changed`) and one new warning (`advance_after_pick`); the limits gain `feeder_grace_ms` and `feeder_queue_wait_ms`. No new journal kind or cause (`CLASSIFIER_VERSION` stays 17).

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum, a held part and a feeder stroke are beliefs and `cycle.place` means commands sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down, over a feeder, holding a part. **A stop that fans out to three controllers over three links is not modelled as one event by anything but the stop core, and the vacuum, the feeder and the lamp are on two of the three.** Nothing in this step is a safety function, and none adds one: the overlap rule, the settle wait, the held-under-stop rule, the confirms and the page's wording stop nothing the E-stop does not.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture). New: `scripts/test_cycle_pick.ps1` (192 checks; 283 after the review round entry below) and `scripts/test_cycle_pick_sweeps.ps1` (110 checks), written as two files because `scripts/test_cycle_sim.ps1` already takes most of the runner's 300 s per file. Every test the plan lists is in them: stroke frames fall while the gantry travels and never while a nozzle is believed or physically inside the feeder (the simulator's monitors read the physical state); no descent before `restAt` plus the settle; a stop mid-stroke leaves the feeder at rest; a stop mid-blow closes the valve; a pick-to-reject run ends with every picked part in the bin (the simulator's part model, not the executor's belief) and no feeder in `q`; an untaught reject refuses the start (`run_check_failed`, whose problem list names `reject_not_taught`, as every plan-check problem does since step 19); air mode still sends no vacuum or feeder frame; and a STOP by the second door after every one of the 40 ops of a two-nozzle run (and before the first), then by the operator's route at 32 tick points, then inside a ZMC call and after a head or a gantry datagram, each checked for what the model's feeders, nozzles and parts were left doing. Further checks: the preflight's three refusals (`nozzle_not_up`, `feeder_busy`, `gantry_board_restarted`) before any `feed` op and a gantry board that announces itself in the middle of a run; every new fault code reached (`feeder_nozzle_down` with the next stroke refused and nothing sent, `feeder_not_at_rest` both when a stroke's last frame never leaves and when the queue is not drained, `gantry_unreachable`, `vacuum_changed` both on a resume and on a running run); an out-of-range feeder or interval refused as `op_refused` with nothing sent; the order of the ops and of the frames of a placement, the vacuum before the Z with no settle, and the pick dwell; a record op that meets a nozzle believed to hold a part (it faults and counts nothing); an exception in the send path after a vacuum frame left (the nozzle is already named held, in the run, in the checkpoint and in the `run.end` event); a pause with a part held (nothing sent, the vacuum neither closed nor refreshed, a resume that carries on, and a resume refused when the vacuum was closed by hand in the pause); a pick op meeting an air run (it faults before it sends anything); the lamp OFF once, last, at the end of a completed run and none after a stop; the frames a pick run may never contain (the vendor's cycle-start frames, `102w`, the pump's two, a blow when it is not enabled, `10<t>Q`); and that the monitors fire on deliberately wrong behaviour (a stroke asked for past the gate, a descent before the tape settled), so a monitor that never fires cannot pass for one that never needed to. **What the sweep printed** (the model's lifts, which are the author's guess at the board): with `106r` ignored by the lifts, 10 of the 40 STOPs left a nozzle physically down and 20 left a part on a nozzle; with `106r` freezing the lifts, 10 and 18; by the operator's route, 10 and 23 (ignored) and 8 and 8 (freezing); inside a ZMC call, 1 down and 6 held; after a head datagram, 6 and 6; after a gantry datagram, 0 down. **That is what a pick run's STOP does in a model, and the model is not the machine.** `scripts/test_cycle_sim.ps1` (539 checks, from 520) was reshaped where it was true of step 19 and false of step 20 by design: the denied-functions check became the nine-primitives check with call sites and the call-graph check (stricter, as above), the "modes this build does not run" test lost `pick_to_reject` and gained a test that it starts, sends nothing in the default world and is ended by an operator STOP, the residual-comment list grew by three functions, and `10188q` joined the forbidden frames. `scripts/test_cycle_http.ps1` (168 checks, unchanged in number) expects `modes_built` to be `air,pick_to_reject` in two places. `scripts/test_run_page.mjs` (356 checks, from 334; 358 after the review round entry below) has a `modes_built` fixture that includes the second mode, pins five executor warnings where it pinned four, and gains the pick-run block (held nozzles, beliefs, the stop wording, escaping, the card's note, the first pick run's two confirms, the `run_mode_unavailable` wording, a Persian entry for every new code). `scripts/sim/machine_sim.ps1` gained the parts model, a copy of the feeder worker's loop, four monitors on the physical state (`stroke_under_nozzle`, `nozzle_in_stroking_feeder`, `descent_before_settle`, `part_dropped_off_bin`) and the stop-problem counters. The full `scripts/run_ps_tests.ps1` run is 40 files passed, 0 failed, 0 not run (the runner now finds the two new files by itself); the journal store, journal service and evidence archive tests pass on python 3.13, the project's cv4env interpreter and python 3.8, and the camera and vision tests on the cv4env interpreter. **Mutation check.** Ten mutants of `cycle.ps1` were each run against the new tests and each is caught: the stroke gate removed, the settle ignored, the `waitfeed` skipped, the queue wait removed, the vacuum opened after the Z move, the lamp switched off in an air run, an after-pick stroke asked for with the nozzle down and the gate gone, the placement counted with a nozzle still holding a part, the `vacuum_off` not held under a pending STOP (caught by the sweep: it drops a held part at the reject station), and the nozzle entered in the held list after its vacuum frame instead of before (caught by the send-path exception check, which exists because the first version of the suite did NOT catch it: the stop core only marks a run stopped and the tick writes the end record, so a STOP between the frame and the entry is not visible in any record; the check on the `run.end` event against the model's open valves was added to the stop-problem list at the same time). Two of the mutants survived the first version of the tests (the held-entry order and the record's held check); both are now caught, and the tests were extended for them, not the mutants dropped.

**Not verified.** Windows PowerShell 5.1 has not run anything here, no real browser has loaded the page, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator, and no test starts a run except against the model. The simulator's feeder worker is a copy of the server's loop, not the loop; its lifts, its vacuum and its parts are the author's model, so what it says about a stop's effect on a nozzle or a part is a model's answer. No feeder, nozzle or part was ever seen to move, and the vendor boards' behaviour on `01<n>k`, `00<n>q`, `106r` and `10190k` is as read from the vendor's code and one earlier live session, not measured for this build. The Persian wording has not been read by a native reader.

## 2026-10-22 (step 20, review round) — a pick start is now refused over a part the machine may still hold, a head reset now moves the vacuum belief, a run does not switch the lamp under a pending STOP, and an after-pick stroke follows the move to the reject station; every one of these is a belief about a part, and none of it is a sensor (open for hamed)

Two independent reviews of the step 20 build above found real defects in how it treats a part it believes is on a nozzle. This entry records what was found, what was changed, what was refused, and what is still open. **Nothing here adds a safety function.** The vacuum is a command, the vendor boards acknowledge nothing, no sensor reads a vacuum or a part, and the new refusal reads the server's own *belief* of each valve: it is only as good as that belief. Nothing in this round has run on the machine.

**What the review found, and what changed.**
1. **A head reset let a held part go and the server did not know.** `Invoke-HeadInit` sends `00<n>q` to every nozzle as part of the vendor's parameter set, and each of those is a vacuum-OFF frame, but it did not move the server's belief of the valve (`$machineState.valves["v_<n>"]`) the way `Send-VacuumFrame` does. A run paused with a part held could therefore be reset and then resumed: the watch (`vacuum_changed`) read a belief that still said "open", and the run carried on over a part that had been let go where the head stood. Now the belief follows each `00<n>q` that left this PC, and a frame that did not leave changes nothing (the reset's message already names the frames that did not leave). ⚠ This moves a belief with a command; nothing reads the valve, and the part has fallen wherever the head was. It agrees with `cycle.json`'s `head_reset_keeps_held`, which is `false`, stored and not read.
2. **A pick run could start over a part the previous run left held.** A STOP closes no vacuum (item 3 of the step 20 entry), so after a STOP, an abandoned pause or a restart a nozzle can still hold a part with its vacuum open, and the next run's first pick would press that part into a feeder pocket or let it go somewhere it does not expect, while its own held list and the journal knew nothing of it. **`Start-Run` now refuses a pick-mode start (`nozzle_holds_part`, nothing sent, no file and no run touched)** when a nozzle the previous run named as held still has its vacuum believed open, or a nozzle of the plan has its vacuum believed open for any other reason (opened by hand). The operator takes the parts off by hand and closes the vacuum, by the page's vacuum buttons or by a head reset; either moves the belief, and the start then goes ahead carrying the warning **`previous_run_held`** (the nozzles, the earlier run), because a part that was let go by closing its vacuum fell where the head stood. Air starts are not refused, and a vacuum open on a nozzle the plan does not use is not this plan's concern.
3. **A restart forgot the belief.** The server's own belief of each valve starts at "closed", and the head board keeps its outputs when this PC restarts, so a checkpoint that named a held nozzle was loaded back with a belief that let the new check pass. `Initialize-RunState` now believes the vacuum of each nozzle the checkpoint names as held to be OPEN again: in memory only, nothing is sent and nothing is read from the board. ⚠ Whether the head board really keeps its outputs across a restart of this PC is as read from the vendor's design, not measured.
4. **The lamp OFF followed a STOP.** `Set-Lamp` never refuses an OFF, so a run that completed in the same step in which the second door had accepted a STOP (every placement done, the tick not yet carrying the stop out) switched the lamp off **after** the stop's own frames. `Set-RunLowerLampOff` now asks the STOP gate first: a pending or halted STOP means nothing is sent and the run's `lamp_off` is `skipped_stop` (the lamp stays as it was). A refused or lost OFF is still `refused` and still does not fail the run. The sweeps now fail on any lamp frame after the first stop frame.
5. **An after-pick stroke was asked for with the head still stopped over the feeder.** It now follows the move to the reject station: the order is `hold`, `boundary`, `move` (reject), `feed`, `wait_gantry`. ⚠ **This is margin, not clearance.** The nozzle is believed up (a belief: no Z frame is acknowledged), the gantry has been told to go, and the stroke's first frame is the feeder's rest state with the `q` one interval later; **no distance between the nozzle and the pocket is measured or checked anywhere**, and the first milliseconds of the move are still over the feeder.
6. **Corrections to the step 20 entry above.** Its list of behaviour changes said `run.end`, the checkpoint and the status carry `held` and `lamp_off`. The checkpoint and the status carry `held`; `lamp_off` is carried by the `run.end` event only, and takes the values `sent`, `refused` and (new) `skipped_stop`. Corrected there and in `docs/CYCLE.md` and `docs/JOURNAL.md`. The old text was an overstatement, not a safety note, and no warning was softened.

**Refused or not built, with the reason.** (a) *A reverse check in the run's watch* (a plan nozzle whose valve is believed open that the run does not name as held would fault the run): not asked for, it adds a fault mode on a belief, and the start refusal already covers the way such a nozzle gets there. (b) *A "the nozzles are empty" action and button* that clears the held record without sending a vacuum frame: the plan gives that button to step 21, and closing the vacuum is a way out that needs no new route. (c) *Refusing an air start over a held part*: an air run sends no vacuum frame and moves no part by command; see open item 3.

**Open items, and decisions for hamed (not taken here).**
1. **An unreadable checkpoint says nothing about held parts.** `state_unreadable` loads a run with no held list and no belief, so a pick start is not refused over a part that run may have left. Only the existing `r_unknown` warning and the operator's abandon stand between that and a pick start.
2. **A part let go by closing its vacuum is only warned about.** `previous_run_held` is the whole record; nothing checks that the head's position when the part fell is clear of it, and nothing senses it.
3. **An air start replaces the previous run's held record.** Its checkpoint overwrites the old one, so after a restart that part is no longer named, and the valve belief restarts at "closed": a pick start is then not refused over it. Before a restart the valve belief still stops a pick start over the same nozzle (`plan_open`). Refusing an air start too is a one-line change if hamed wants it.
4. **No clearance distance is measured for an after-pick stroke** (item 5 above). The `feeder_nozzle_down` gate and the timing model are what hold.
5. **The refusal reads the server's belief of each valve.** A vacuum opened by anything that does not go through this server (the vendor's own software, a hand on the board) is not seen, and a head board that was reset or power-cycled while the server believed a vacuum open is believed open still.
6. **Steps 18, 19 and 20's open items stand unchanged**, including whether the E-stop cuts the vacuum pump and what a held part then does, whether a software STOP should drop a held part or raise a nozzle, and the unproven effect of `106r` on a Z lift.

**Behaviour changes, as a list.** Stricter: a pick-mode start is refused over a part the previous run left held and over a plan nozzle whose vacuum is believed open (`nozzle_holds_part`); a paused run is no longer resumable after a head reset let its part go (`vacuum_changed`, as before, now reachable); the lamp OFF is not sent under a pending STOP. Looser: none. Different: a new refusal (`nozzle_holds_part`), a new executor warning (`previous_run_held`), a new `lamp_off` value (`skipped_stop`), the after-pick stroke's place in the op order, and a restart believing the vacuum of a checkpoint's held nozzle open. **No check, interlock or test was removed or weakened:** one expectation was changed on purpose, the op order of the after-pick feeder in `scripts/test_cycle_pick.ps1` section 1, and the sweeps gained a check.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum, a held part and a feeder stroke are beliefs and `cycle.place` means commands sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down, over a feeder, holding a part. **A stop that fans out to three controllers over three links is not modelled as one event by anything but the stop core.** The new refusal stops no motion and is not a safety function: it is a check on a belief that a person must still act on.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture). `scripts/test_cycle_pick.ps1` grew from 192 to 283 checks: the held ledger traced through a run (a nozzle is `picking` once its vacuum frame has left and `held` once the pick is done, and gone once the vacuum is told to close, each in the run, the checkpoint, the server's belief and the model's valve); `Get-RunPickStartView` on its own, with and without a valve table; a start refused over a part the previous run left held (nothing sent, the run, plan, checkpoint and data files byte-identical, an air start not refused, a plan nozzle opened by hand refused and a nozzle outside the plan not); an operator STOP followed by a re-arm with no head reset (refused), then the vacuum closed by hand and the start accepted with `previous_run_held`; a restart simulated through `Initialize-RunState` (loaded as interrupted, the belief open again, nothing sent, the start refused, then accepted after the vacuum is closed); a head reset with a paused held run (the belief moves, the resume is refused `vacuum_changed`, an abandon then a start carries `previous_run_held`, and a `001q` that did not leave changes nothing); `pause_each` on three parts pauses exactly twice, each time with an empty held list; the settled check with a stroke queued; the boundary's bounded wait (`feeder_not_at_rest`, "after the run was to pause"); the lamp OFF refused (`lamp_off: refused`, the run still completes) and skipped under a STOP at the last record (`skipped_stop`); a vacuum or blow frame that does not leave this PC at four sites (`001k`, `001q`, `0013k`, `0013q`); and the nine pick op kinds as an exact list with the air guard run over each of them. `scripts/test_cycle_pick_sweeps.ps1` (110 checks, unchanged in number) now fails on any lamp frame (`10190k` or `10190q`) after the first stop frame. `scripts/test_run_page.mjs` is 358 checks (from 356): a Persian entry for `nozzle_holds_part` and `previous_run_held` found by scanning the executor's own code lists, six executor warnings pinned where five were, the warning rendered with its nozzles, and the refusal's wording. `scripts/test_cycle_sim.ps1` (539 checks) and `scripts/test_cycle_http.ps1` (168) are unchanged in number. The full `scripts/run_ps_tests.ps1` run is 40 files passed, 0 failed, 0 not run; the journal store, journal service and evidence archive tests pass on python 3.13, the project's cv4env interpreter and python 3.8. **Existing expectation changed on purpose:** the op order of the after-pick feeder in `scripts/test_cycle_pick.ps1` (section 1 and the order check in section 4), which the builder's first version of that file pinned in the old position; nothing was loosened and the sweeps gained a check. **Mutation check.** Twenty-five mutants were each run against the new tests on a copy of the tree and each is caught by the section written for it: the head reset leaving the belief alone; the belief never read; a plan nozzle with an open valve not counted; a held nozzle's open valve ignored; a restart not carrying the belief; the warning never raised; an air start refused as well; the lamp OFF sent under a pending STOP (caught by the pick test and by the sweeps); a refused OFF recorded as sent; the old after-pick order; a nozzle recorded as held straight away; the hold op and the vacuum op not writing the checkpoint; `pause_each` taken after the pick; the settled check ignoring the queue; the boundary never giving up; `dwell` and `blow_off` dropped from the pick op kinds; a vacuum-on that did not leave still leaving the nozzle held, and a vacuum-off that did not leave still dropping it; a blow pair registered before its opening frame left, and forgotten although its closing frame did not leave; the Persian entries for the new refusal and the new warning removed.

**Not verified.** Windows PowerShell 5.1 has not run anything here, no real browser has loaded the page, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator, and no test starts a run except against the model. That the head board keeps its outputs when this PC restarts, that a closed vacuum lets a part go, and what the lamp does are as read from the vendor's code and one earlier live session, not measured for this build. The Persian wording of the new refusal and warning has not been read by a native reader.

## 2026-10-22 (step 21) — the machine can now place parts on a board, with the part check off, and a stopped run can be taken up again; a recovery moves the gantry after a stop and carries a held part to the reject station; a head reset can leave a held part's vacuum open if hamed turns a switch on; every part count is a belief, and a placement is "placed, unchecked" (open for hamed)

The production-cycle plan's step 21, "Places and production with the part check off, and a stop recovery that neither drops nor repeats a part". Steps 18 to 20 built the executor for `air` and `pick_to_reject`. **This step lets it put a part on a board**: a third mode, `production`, that picks a part from a feeder, turns R, carries it to the placement's point, lowers the nozzle to the place depth, closes the vacuum there and goes back up; and **a way to take a stopped or interrupted run up again**, which moves the gantry after a stop. `POST /api/run/start` and the card now start all three modes (`modes_built`: `air`, `pick_to_reject`, `production`). Nothing starts a run by itself: not the server's start, not the tick, not a restart, not a status poll, not a page that opens. **The first real production run, and the first real recovery, happen only with hamed present and a hand on the E-stop, with the pump started by him (the cycle never switches it)**, and nothing in this build has ever run on the machine. hamed's decision (2026-10-21) that production may run with the part check off stands: **the part check is not built (it is step 22's), and the plan's `part_check: on` is still refused.**

**What changed, and why it touches safety.**
1. **A nozzle with a part on it is now pressed onto a board, for the first time.** The place depth is the check's (the board plane fitted through the touch points at the part's point, less the package thickness, plus `place_press_mm` and the nozzle's tip delta) and it is **commanded, never measured**: the head board reports no height and acknowledges nothing. A lift that is physically lower than the server believes crushes the part and loads the board and the nozzle; a lift that is higher lets the part go from a height and it lands off its pad. Package thicknesses are `nominal` unless somebody measured them (`thickness_nominal` is a warning, not a block), and `place_press_mm` is `assumed` 0. The simulator crushes a part and drops one from height (`part_crush`, `part_dropped_high`) and the tests show those monitors fire; **the machine has no such monitor.** The start refuses what the data cannot support (`board_not_touched`, `place_outside_touched_area`, `package_thickness_unknown`, `depth_over_max`, `target_outside_limits`), and that is a check of inputs, not of the board.
2. **`placed` means the vacuum was told to close at the place depth, and nothing more.** No sensor reads a vacuum, a part or its angle, and the vendor boards acknowledge nothing. Every placement of a production run is recorded `placed_unchecked` (`cycle.place`, `part_check: off`); the status, the journal and the production record say "unchecked" and never "placed" without it. ⚠ **A run on an empty tape, with the pump off, or with a part that stayed on the nozzle, reports every placement all the same.** The production counter now counts parts nobody verified: the record carries `unchecked`, so a reader can tell them apart from a run whose parts a camera looked at (step 22), and an air or `pick_to_reject` run is `route_test` and never adds to the production counter.
3. **The placement ledger, and a fourth state written before the frame.** Each placement is pending, `held`, `releasing` or `placed`; the checkpoint (`run-state.json`, atomic, on every change) keeps it. `releasing` is written **before** the vacuum-off frame leaves, so a server that dies between the frame and the next write cannot forget that it may have let a part go; after a restart a `releasing` placement is counted placed and **unverified**, and is never repeated. The plan names three states; the fourth is the author's, added so that the error the books can make is the visible one (a gap) and not the invisible one (two parts on one pad). A placement counted by the vacuum-off frame is counted in that step, not after R is back (there is no `record` op in a production run).
4. **A stopped run can be resumed, and the resume moves the machine.** `Resume-Run` on a `stopped` or `interrupted` run is `Resume-StoppedRun`. A stop disarms and forgets the datum, so the operator brings the machine back the vendor's way first (ARM, the head reset, the datum); a resume straight after a stop is refused by the plan check (`run_check_failed`, `gantry_not_ready`) with nothing sent. The recovery refuses a changed data file (`run_files_changed`), an unreadable plan (`run_plan_unreadable`), a datum of another frame, a board that restarted, a limit report and an R turned by hand, and a plan nozzle that holds a part the run does not own (`nozzle_holds_part`); with a part still held it needs the reject station (`held_no_reject`). Then it runs a **prelude** before the first pick: it turns back every R the stopped run left turned (`r_open`), then, for each nozzle still holding a part, moves the gantry to the reject station, lowers the nozzle to the drop depth, closes the vacuum, raises it. **A held part is never placed by a recovery**: it was picked under a stop, nothing says it is still on the nozzle, and the part check is step 22's, so it is thrown away (counted `rejected`) and its placement goes back to pending. ⚠ **That prelude is a gantry move and a Z move with a nozzle that may physically still be down** (the effect of `106r` on a Z lift is unproven), and the preflight's "every plan nozzle believed up" is a belief. The simulator's sweep stops a run after every one of its 40 ops and recovers each time; the machine has not.
5. **A head reset lets a held part fall, by default, and the page now says so.** The vendor's reset sends `00<n>q` to every nozzle, which closes every vacuum: a part held on a nozzle falls where the head stands. The run is told at once (`Resolve-RunAfterHeadReset`): a part let go while the nozzle was told to be at the place point, or whose vacuum-off was already on its way, is counted **`placed_unverified`** (it may be on the board; a second part on the same pad is the worse error, so it is never repeated), any other is **`lost`** and its placement goes back to pending. The page asks a confirm before Reset, before the head reset and before «همهٔ وکیوم‌ها خاموش» when a part is held with its vacuum open: «نازل‌های {n} قطعه نگه داشته‌اند. ریست هد خلأ را قطع می‌کند و قطعه همان‌جا می‌افتد. اول E-Stop را بزنید و قطعه‌ها را با دست بردارید، بعد «نازل‌ها خالی‌اند» را بزنید.» **It is a confirm, not a block, and it stops nothing**; the per-nozzle valve buttons and the vacuum calibration's release send one command that can let a held part go too, and **had no such confirm in the first version of this step; the review round below gave them the same one** (the former open item 6).
6. **`cycle.json` `head_reset_keeps_held` is now read. It is false, and stays false until hamed turns it on.** When true, the head reset leaves out `00<n>q` for the nozzles a stopped, interrupted or paused run holds a part on (vacuum believed open) and sends it to the rest, and the resumed run carries those parts to the reject station. ⚠ **Nobody has observed whether the vendor's `101w` homes the lifts correctly with those frames left out**, nor what a part held on an open vacuum does while a head homes; the vendor's reset path has no timeout anywhere, and whether the board reports a completed reset at all is still open (`docs/udp-protocol.md` sections 10.30c and 10.38). No route sets the switch; it is changed by editing `cycle.json`. The page reads the switch and says the vacuum is left open when it is on (and the cautious thing, that the part falls, when it cannot read it).
7. **«نازل‌ها خالی‌اند» (`POST /api/run/nozzles-empty`) is the operator's word.** It settles every held nozzle of a stopped or interrupted run as `removed` (the placement goes back to pending), except a placement that was `releasing`, which nobody can settle and which counts placed and unverified. It **sends nothing and closes no vacuum** (the head reset does), it is refused on a running or paused run, and no sensor reads a nozzle: if the operator is wrong, a part is on a nozzle, or on the board, that the books say is gone.
8. **A recovery after a software stop is not a recovery after an E-stop's cut.** A software stop reaches the controllers over three independent links and only the E-stop is known to reach all three; the recovery assumes the machine is where the stop left it, and it checks that by beliefs (the datum, the counters, the held list). After an E-stop the operator re-arms and homes, and the same recovery then runs; whether the head board's lifts, the vacuum pump and a held part survive that is as unrecorded as it was.

**Open items, and decisions for hamed (not taken here).**
1. **`head_reset_keeps_held`.** Whether to turn it on, after he has seen `101w` home the lifts with the `00<n>q` frames left out; what a held part does while the head homes with its vacuum open. Today a held part falls where the head stands.
2. **Whether a software STOP should drop a held part, or raise a nozzle.** As built it does neither (step 20 item 2 stands), so a stop in the middle of a place can leave a nozzle down on a board with a part in its vacuum. The sweeps print how many stops did that in the model (below); the effect of `106r` on a Z lift is unproven.
3. **The place depth's inputs are nominal.** A `nominal` thickness, an `assumed` press and a tip delta nobody measured against this board are what the nozzle goes down to; hamed's first run should be with the board at a known height and a part at a known thickness.
4. **Whether a recovery should be refused after an E-stop**, or after any stop with a nozzle believed down at the place point. As built it is allowed whenever the checks pass; it is not a safety function and the operator decides.
5. **An `uncertain` placement is counted placed.** A part let go by a head reset at the place point, or whose vacuum-off was in flight when the server died, may be on its pad or on the floor; the books say placed and unverified and the page says how many. The other choice (place another) risks a second part on one pad. It is a decision hamed may want the other way round.
6. ~~The per-nozzle valve buttons and the vacuum calibration's release have no held-part confirm.~~ **Closed in the review round (entry below):** the vacuum's close, the blow's open, the purge and the calibration's release each ask the held-part confirm when the run says the nozzle holds a part. A confirm, not a block.
7. **Steps 18 to 20's open items stand unchanged**, including whether the E-stop cuts the vacuum pump and what a held part then does, the blow's and the pump's polarity (the cycle sends neither), and the overlap rule's bounds.

**Behaviour changes, as a list.** Stricter: a resume of a stopped run is refused by the plan check unless the machine has been brought back (`gantry_not_ready`); a recovery refuses a changed data file, an unreadable plan, a nozzle it does not own and a held part with no reject station; a production start is refused over a part the machine may still hold, like `pick_to_reject`; the page asks a confirm before a reset or an all-vacuums-off over a held part. Looser: none. Different: a third mode is startable; a stopped or interrupted run is resumable (before: `run_not_resumable`) and the resume moves the gantry; a new route, `POST /api/run/nozzles-empty`, is let through the busy gate with the rest of `/api/run/` (its handler refuses a running, pausing or paused run and sends nothing, which a test runs; the allowlist test records the decision); `head_reset_keeps_held` is read (default false: the behaviour is unchanged until it is turned on); a head reset tells a stopped run what it let go; the refusal of a resume carries the plan check's brief; `run.start` carries `kind` and `mode`; a run that completes writes one record to the production log (`production` or `route_test`); one new journal kind (`cycle.reject`), one new refusal family (`held_no_reject`, `run_plan_unreadable`) and one new warning (`resumed_after_stop`); `CLASSIFIER_VERSION` is 18 (the registry grew: `cycle.reject`, and the wording of `run.resumed` and `cycle.place`; no classifier rule changed and no stored row changes cause). **No check, interlock or test was removed or weakened**: the tests that pinned "production is not built" were reshaped to the built state, each stricter (the refusals name their code and their problem list).

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers, so nothing stops this machine automatically except software that may itself have failed; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum, a held part, a feeder stroke and a part on a board are beliefs and `cycle.place` means commands sent; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down on a board, holding a part or having just let one go. **A stop that fans out to three controllers over three links is not modelled as one event by anything but the stop core, and the vacuum, the feeder and the lamp are on two of the three.** Nothing in this step is a safety function, and none adds one: the ledger, the recovery's refusals, the confirms and the counts stop nothing the E-stop does not.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture). New: `scripts/test_cycle_place.ps1` (154 checks), `scripts/test_cycle_place_sweeps.ps1` (45), `scripts/test_cycle_place_sweeps_released.ps1` (52) and `scripts/test_cycle_place_stops.ps1` (89), with the shared `scripts/lib/place_sweep.ps1`; every test the plan lists is in them (the counts are those after the review round, entry below). **A full production run places every part within 0.01 mm of its target and 0.03 degrees of its angle on the model's board** when the true offsets equal the calibrated ones, with no drag, no crash and no crush; **with true offsets that differ from the calibrated ones the placement error equals the offset error** (and the run still records the placement unchecked); **a STOP after every one of the 40 ops of a two-part run, then the operator's reset and the resume, ends with the run complete 2 of 2, exactly one part on each pad, nothing placed twice, and the held list equal to the model's open vacuum valves**, in three variants (the reset leaves the held parts, at every op; the operator takes them off and presses «نازل‌ها خالی‌اند»; nobody touches the nozzles and the reset lets them fall, each at every stop point after which a part is held). **"Nothing lost" holds for the first two. In the third a part let go with the carriage at or near the place point is counted placed and UNVERIFIED and is never picked again, and the model shows it either seated on the pad (the nozzle was down) or DROPPED on or beside it (the nozzle was still up): that is a dropped part the books call unverified, not a seated one, and the first version of this paragraph said "nothing lost" of all three variants, which an exhaustive run (`-Stride 1`) showed false.** The same truth holds after a stop by the operator's route between ticks, a stop raised inside a primitive (after each kind of head datagram, the vacuum-off frame of a place among them, after gantry datagrams and after ZMC calls), a **server restart** between the stop and the reset, and a **second stop of the recovered run**; **a head reset with a part held sends `00<n>q` to every nozzle with `head_reset_keeps_held` false and skips the held nozzles with it true** (asserted on the wire); the ledger in the checkpoint (`releasing` before the frame, `placed` after it); the records (a stopped run writes none; a resumed one that completes is not `clean`); and `test_production_counters` still passes through the extracted `Add-ProductionRecord` (20 checks). **What the sweeps print** (the model's lifts and parts, which are the author's guess, not the machine): of the 40 stops of the stop-after-every-op sweep, 10 left a nozzle physically below the surface-clear height and 21 left a part on a nozzle 3 s later; of the 46 stop-and-recover scenarios of the second sweep file (23 stop points after which a part is held, each with the reset letting the parts go, by hand and untouched), 16 and 42; of the 57 stops of the stops file (the operator's route, inside a primitive, a restart, a second stop, the place leg), 14 and 37. **That is what a production run's STOP does in a model, and the model is not the machine: a stop raises no nozzle and closes no vacuum.** `scripts/test_cycle_sim.ps1` (541 checks), `scripts/test_cycle_http.ps1` (168) and `scripts/test_run_page.mjs` (423 after the review round) were reshaped where they were true of step 20 and false of step 21 by design (the refusal of a resume after a disarm is now `run_check_failed` with `gantry_not_ready` in the problem list; `modes_built` includes `production`; the page's «تولید» is enabled and its confirm, the held-part confirms and the recovery buttons are pinned, each Persian entry found by scanning the code lists) and gained the recovery block. `scripts/sim/machine_sim.ps1` gained a board with parts that lie where a nozzle's tip let them go, a crush and a drop-from-height monitor, true offsets that can differ from the calibrated ones, and the helpers of the operator's reset and of a hand taking a part off a nozzle. **Mutation check.** Two mutants of `cycle.ps1` that the first version of the tests did not distinguish were each run and are now caught: a part let go anywhere counted `placed_unverified` (the 2C sweep fails with a part missing from its pad), and `Complete-RunCarry` leaving the placement `held` (an effect only visible in the run's own books, which the check in `scripts/test_cycle_place.ps1` section 11 reads the instant the carry's vacuum-off completes). The full `scripts/run_ps_tests.ps1` run is 43 files passed, 0 failed, 0 not run (44 after the review round below, which added a file; the runner finds new files by itself; one HTTP-test timing bound, the door's RAPIDSTOP within 100 ms of wall time, read 105.9 ms in one run and 39.2 ms in the next, and was not loosened); the journal store, journal service and evidence archive tests pass on python 3.13, the project's cv4env interpreter and python 3.8, and the camera and vision tests on the cv4env interpreter and python 3.13 (python 3.8 has no `cv2`).

**Not verified.** Windows PowerShell 5.1 has not run anything here, no real browser has loaded the page, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator, and no test starts a run except against the model. The simulator's board, parts, lifts and vacuum are the author's model: what a sweep says about a stop's effect on a nozzle, a part or a pad is a model's answer. No part was ever seen to be placed, and the vendor boards' behaviour on `00<n>q` with a held part, on `101w` with those frames left out, on `106r` and on a vacuum closed at a place depth is as read from the vendor's code and one earlier live session, not measured for this build. The Persian wording has not been read by a native reader.


## 2026-10-22 (step 21, review) — a held part counts as "may be over the pad" from the moment the carriage is sent there, a recovery keeps the run's own R and limit baselines so a turn by hand or a limit report still refuses it, a checkpoint that cannot be written ahead of a place command stops the run with the command unsent, the per-nozzle valve buttons ask the held-part confirm, and a fresh start over a resumable run is warned and asked (open for hamed)

A review of the step-21 entry above (two lenses, one blocking finding, three should-fix findings on the code and three on the tests, and nits) was checked against the code, and every blocking and should-fix finding was real. Nothing in this round adds a safety function; **every change below makes the books err in the direction that leaves a gap an operator can see rather than two parts on one pad, or refuses a recovery the first version let through.** The first real production run, and the first real recovery, still happen only with hamed present and a hand on the E-stop, with the pump started by him; nothing in this build has run on the machine.

**What was wrong, and what changed.**
1. **Blocking: a part could be dropped on a pad and then placed a second time.** The first version marked a held part `at: place` only when the place `z_down` op ran. A STOP accepted after the carriage was sent to the pad, or after it arrived and while R was still settling, left the entry at `carry`; a reset that closed the vacuum then let the part fall on the pad, the recovery read it as `lost` (let go on the way), put the placement back to pending, and a second part was picked for the same pad. **Now the entry goes to `to_place` and the checkpoint is written BEFORE the move to the place point leaves, and to `place` when the arrival read-back has seen the carriage there (again before the nozzle is sent down).** A part let go from `place`, or from `to_place` when the move had had time to finish, is counted `placed_unverified` and never repeated. `to_place` is judged by the move's own timing in memory (when it was sent, how long the model says it takes) with a margin of `leg_margin_ms` = 150 ms on the early side: the stop's time is taken before the stop core cancels the move and the carriage does not stop on the spot. A stop before that is `lost` (the carriage was between the feeder and the pad) and the placement is picked again. **After a server restart there is no timing and a `to_place` part is read as "may be over the pad"**: the ZMC finishes a move whether or not this server is alive. A `z_down` that is refused leaves the `place` marker as it is (see "rejected" below).
2. **Should fix: a recovery forgave an R turned by hand and a limit report.** `Start-RunCore` on a recovery rebuilt `r_base` and `limit0` from the machine as it stood at the resume, so `r_changed` and `limit_token` could never fire for anything that had happened since the stop. **Now the recovery carries the stopped run's own baselines** (its R zeros, in the same session; after a restart, the count now less the turns the checkpoint says were left open) **and takes the smaller of the old limit baseline and the count at the current datum** (a Reset re-homes, and homing itself can raise a limit report, so what was reported before the datum is forgiven and what was reported after it is not), and **`Get-RunWatchProblem` runs before anything is installed and before the prelude moves anything**. ⚠ After a restart the server's R count starts at zero, so **an R turned by hand while the server was down cannot be seen**; that is the same open-loop residual as at a start and the operator is asked to look.
3. **Should fix: a write-ahead that could not be written was ignored.** The `releasing` ledger state before a vacuum-off frame, and the `to_place` / `place` markers before a move or a Z-down, wrote the checkpoint and went on to send the command whether or not the write reached disk. **Now a write that fails puts the state back, sends nothing, and faults the run `checkpoint_not_written`** (a new fault code, with a Persian entry). The command is never ahead of its record. The write is `Write-JsonAtomic`, so a failure leaves the previous file as it was.
4. **Nit: `Resolve-RunReleasing` counted a nozzle twice.** For a `releasing` placement whose nozzle was still held with its vacuum closed by hand it counted the placement here and again in the recovery's held-list pass (uncertain 2, two `cycle.place`). **Now it hands that nozzle to `Resolve-RunHeldReleased`, once;** in a session where the valve is still believed open the placement goes back to `held` and the checkpoint is saved.
5. **Nit: `previous_run_held` was raised again after the operator had dealt with it.** `Get-RunPickStartView` folded the released outcomes of a COMPLETED run into the next start's warnings. **Now only a stopped or interrupted run's are folded.**
6. **Nit: a fresh start over a resumable production run was silent.** The new run's ledger is empty and replaces `run-state.json`, so on the same board it places on filled pads and the old run can no longer be resumed. **Now the start carries a warning `previous_run_resumable` ({run_uid, placed, total}), and the page asks a confirm after the start confirm** (a confirm, not a block: the board may be a new one; a refusal with an override was the other choice and is hamed's to ask for).
7. **Nit: the per-nozzle valve buttons and the calibration's release had no held-part confirm** (the former open item 6). **Now the vacuum's close, the blow's open, the purge and the calibration's release ask the same confirm as Reset when the run block says the nozzle holds a part.** A confirm stops nothing; it is the operator's word that the part may fall.
8. **Journal registry.** `CLASSIFIER_VERSION` is 18 (was 17), with the pins in `scripts/test_journal_store.py` and `scripts/test_cycle_data.ps1`; no classifier rule changed. A stale comment at `finishRun` in the page was corrected.
9. **Tests (three findings):** the sweep's oracle disagreed with the executor about a part that falls over the pad with the nozzle still up (the executor counts it placed and unverified, the oracle expected it lost); `-Stride 1` failed two checks (2C, ops 13 and 33). The oracle now treats a placed-unverified placement whose part lies dropped on or beside its pad as covered (`part_dropped_high` is allowed up to lost + uncertain), variants B and C are sampled at EVERY stop point after which a part is held (in a file of their own so each stays inside the runner's 300 s), and the recovery of a server restart is tested against an edited data file (`run_files_changed`) for all three files.

**Rejected, with the reason.** *Reverting `at` to `carry` when `Move-NozzleZ` is refused* (the finding's optional suggestion): a refused Z-down leaves the nozzle up with the carriage over the pad; if a reset then lets the part go it falls from height onto or beside the pad, and `lost` would put the placement back to pending and pick a second part for it. Counting it placed and unverified costs a gap the operator can see; the other costs two parts on a pad. The sweep prints and the test pins which side stands (a dropped part counted unverified). *A refusal of a fresh start over a resumable run:* kept as a warning and a page confirm, not a block, because starting a new board after a stopped one is the ordinary way on; hamed may want the refusal.

**Open items, and decisions for hamed (not taken here).**
1. **The leg margin (`leg_margin_ms`, 150 ms) and the leg timing are the author's model of how long a move takes.** The real carriage may be faster or slower; the margin errs toward "may be over the pad". Nobody has timed a real move against the server's prediction.
2. **After a restart every part let go on the way to the pad is read as "may be over the pad".** That is deliberate (the ZMC finishes its move), and it means a restart can turn a part that really fell between the feeder and the pad into a gap on the board that the books call placed and unverified.
3. **A fresh start over a resumable run: warn, or refuse unless confirmed on the server?** As built the page asks and the server warns; a script that posts to `/api/run/start` is not asked.
4. **Steps 18 to 20's and step 21's other open items stand unchanged** (the entry above: `head_reset_keeps_held`, what a software STOP does to a nozzle, the place depth's nominal inputs, whether a recovery should be refused after an E-stop, whether an uncertain placement is counted placed).

**Behaviour changes, as a list.** Stricter: a recovery refuses an R turned by hand and a limit report since the datum (`r_changed`, `limit_token`) with nothing sent; a production op whose checkpoint cannot be written ahead of the command sends nothing and faults the run (`checkpoint_not_written`); a part held over the pad before the nozzle goes down is no longer re-picked after a reset; the valve buttons, the purge and the calibration release ask a confirm over a held part; a fresh start over a resumable production run warns and asks. Looser: none; **no check, interlock or test was removed or weakened** (the oracle of the sweep was corrected toward the executor's safer reading, and its sampling widened). Different: a held entry has a fourth position, `to_place`; the held part's marker is written one op earlier than in the first version of this step; one new fault code and one new warning code; `CLASSIFIER_VERSION` 18.

**⚠ Residuals, unchanged and restated.** A single-channel E-stop that needs a person, and the only stop known to reach all three controllers, so nothing stops this machine automatically except software that may itself have failed; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host, relative to this session's datum); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height, an R angle, a vacuum, a held part, a carriage position and a part on a board are beliefs, and `to_place`, `place` and `placed` are commands sent and not facts; no software stop is proven to reach the head board's Z lifts or rotations, and the effect of `106r` on a Z lift is unproven, so a stopped run may leave a nozzle down on a board, holding a part or having just let one go. **Nothing in this round is a safety function:** the markers, the baselines, the write-ahead and the confirms refuse or warn; none of them stops a machine the E-stop does not.

**Tests** (pwsh 7.4.6 on Linux, every run serialised by a lock, fa-IR culture). `scripts/test_cycle_place.ps1` is 154 checks (from 130; new sections (9f) and (12)), `scripts/test_cycle_place_stops.ps1` 89 (from 51; new section (7), the place leg and the checkpoint), `scripts/test_cycle_place_sweeps.ps1` 45 (recovery A after every op, as before) and the new `scripts/test_cycle_place_sweeps_released.ps1` 52 (recoveries B and C at every stop point after which a part is held; the first sweep file sampled them at critical points or every sixth op, which skipped every `wait_gantry` and hid the two failures the review found with `-Stride 1`); `scripts/test_run_page.mjs` is 423 checks (from 404: the Persian entries for `checkpoint_not_written` and `previous_run_resumable` found by scanning the code lists, the held-part confirm on the valve buttons, the purge and the calibration release, the start-over confirm); the pins of `CLASSIFIER_VERSION` in `scripts/test_journal_store.py` and `scripts/test_cycle_data.ps1` are 18. **What the new tests check, each against the model's board and the checkpoint on disk:** a part let go while the carriage is on its way is lost when the leg is long enough and placed-unverified inside the 150 ms margin (and on the model's fast legs); the carriage seen to arrive with the nozzle still up, the part falls on or beside the pad and no second part is picked for it; a stop in the wait for R; `to_place` on disk before the first MOVE of the leg leaves and `place` before the nozzle goes down; a restart forgets the leg's timing and reads "may be over the pad"; an R turned by hand between stop and resume refused `r_changed` and accepted once turned back; a limit reported before the Reset forgiven and one after it refused `limit_token`; a checkpoint write that fails before the move, before the Z-down, before the vacuum-off frame: the run faults `checkpoint_not_written`, no such frame is sent (counted on the wire), the ledger stays `held`; a restart plus an edited `feeders.json`, `cycle.json` or `nozzle-calibration.json`: the recovery is refused `run_files_changed`, naming the file, with nothing sent; `previous_run_held` only for a stopped or interrupted run, `previous_run_resumable` when it placed parts; a `releasing` placement counted once. **Mutation check.** Fourteen mutants of `cycle.ps1` were each run against the new tests on a copy of the tree: the arrival marker removed (run against two test files); the result of the `to_place` write-ahead ignored; the result of the `place` write-ahead ignored; the result of the `releasing` write-ahead ignored; the leg margin set to 0; the R zeros re-baselined at a recovery; the limit baseline not taken from the datum; the limit baseline set to 0; the released outcomes of a completed run folded into the next start; `previous_run_resumable` never raised; `files0` not loaded after a restart; and `Resolve-RunReleasing` counting a nozzle itself as well as the held-list pass (the pre-fix double count). **Thirteen are caught. One survives, and it is observably equivalent:** disabling only the delegation to `Resolve-RunHeldReleased` in `Resolve-RunReleasing` leaves the in-session branch, which puts the placement back to `held` and lets the held-list pass count it once, so the books come out the same; the variant that removes both branches (the pre-fix double count) is caught by three checks. The full `scripts/run_ps_tests.ps1` run is 44 files passed, 0 failed, 0 not run (the first run of this round was 43 passed and 1 failed: `scripts/test_vcal_page.mjs` loads only the calibration block, which now calls `prdValveHeldConfirm` from the RUN block, so its stand-in page gained a recording stand-in for it and one check that the release asks the confirm and sends nothing when it is refused; the second run was clean; no timing bound was loosened). The journal store, journal service, evidence archive, camera and vision suites pass on python 3.13, the project's cv4env interpreter and python 3.8 where they can import (python 3.8 has no `cv2`); `scripts/test_cycle_place_stops.ps1 -Stride 1` (every stop point, 135 checks, 156 s) passes too, which the default run does not take.

**Not verified.** Windows PowerShell 5.1 has not run anything here, no real browser has loaded the page, and nothing has run on the machine: no datagram or request went to any machine address, every ZMC call and board datagram went to the simulator. The simulator's lifts, board, parts and move timing are the author's model: what the sweeps say about a stop's effect on a nozzle, a part or a pad, and whether a stop within the leg margin is "over the pad", is a model's answer. The vendor boards' behaviour on `00<n>q` with a held part, on `101w` with those frames left out, on `106r` and on a vacuum closed at a place depth is as read from the vendor's code and one earlier live session, not measured for this build. The Persian wording of the new entries (the checkpoint fault, the resumable-run warning, the valve and start-over confirms) has not been read by a native reader.

## 2026-10-23 — nozzle-tip autofocus: a new Z-moving routine (session kind `focus`) moves ONE nozzle through a short bounded window about the depth the operator set by hand, scores every depth without finding the tip, and leaves the nozzle at the sharpest depth; every depth is a command, no focus depth is measured, and nothing in it was ever run on the machine (open for hamed)

Written BEFORE the code, as the standing rule asks, from the design of this work (a design note and a study of simulated frames that are not kept in this repository) of the owner's request of 2026-10-23: the calibration card's tip search reported «نوک نازل نامعلوم ... پیدا نشد» and «تصویر ... ثابت نشد», and he asked for an automatic focus that picks the depth at which the nozzle tip is best seen. The camera has no focus motor; the only thing that changes how sharply the bottom camera sees a tip is the nozzle's own Z (the object distance). So **autofocus here is a Z move.** This entry says what that adds, what it does not claim and what the tests are meant to cover; the tail of the entry is rewritten with the real test figures when the work is done (marked below), and nothing above the marker is softened by that.

**What is added.**
1. **A new Z-moving routine.** The camera service gets a fourth planned session kind, `focus` (`vision_session.plan_focus` and `FocusSession`), with `disposition = "report"`: it stores nothing, writes no calibration file, and `nozzle-calibration.json` is not read for a depth and not written. The page (block «۲-الف») executes its ops one at a time through the PowerShell server's existing routes (`light`, `z`, `wait`), after one confirm dialog that states the envelope below; the service never sends a datagram. The plan has no `moveto` and no `r`: **the gantry does not move and no nozzle turns**, so it needs no bottom map, no J, no offset, no part, no feeder and no cycle, and `Session.check_pose` holds the gantry to the pose it was begun at.
2. **The Z envelope (all of it is a DECISION, none of it a measurement).** Depths are mm below home (+ deeper), **as commanded**. The window is given relative to the depth the operator set by hand over the bottom camera (`z_ref`, the commanded Z of the chosen nozzle): `[lo, hi]` with `lo` in `[-AXES_WINDOW_UP_MAX_MM, -0.25]` and `hi` in `[0.25, AXES_WINDOW_DOWN_MAX_MM]` (2.0 mm above, 1.0 mm below, the existing B3 decisions, reused, not relaxed); the default window is `[-2.0, +0.5]`. The top of the scan is `max(z_ref + lo, one step)` (never the home position), the bottom is `z_ref + hi` (**never deeper than `z_ref` + 1.0 mm**), the step is 0.25 mm (`AXES_SWEEP_STEP_MM`), and every z is a multiple of 1/`z_pulses_per_mm`. The plan is refused (`z_scale_unknown`) when the head's pulses-per-mm is unknown; it is not planned at an assumed 100.
3. **The order of moves.** The lower lamp is turned on. Every other nozzle the status believes down is **raised first and waited for** (`_raise_ops(status, keep=(nozzle,))`). The **first move of the chosen nozzle is UP**, to the top of the window. The score is taken at the top, then the nozzle descends in single steps, **monotonically**, and the descent **stops after two consecutive falls of the score or at the bottom, whichever comes first**. The estimate (a parabola through the three samples around the largest) is **never deeper than the deepest depth already scanned**, and the nozzle goes to it by **one move UP**. `max_depths = 1 + floor((bottom - top) / step)` and `max_z_moves = max_depths + 2` (the first move up, each deeper depth, the move back to the estimate, and the restore after a failure); the session **aborts with `focus_move_budget`** if the running plan would ever exceed it, which is a guard against a bug in this code and is tested with a hostile rig. For the default window and a nozzle set at 6.0 mm that is 11 depths and 13 moves, from 4.0 mm to 6.5 mm. No other nozzle moves during the scan. Every wait after a Z move is `_wait_ms` (300 ms + 100 ms per mm moved at the configured `z_ms_per_mm`), never shorter, and the sample is taken only after it.
4. **Where the nozzle is left.** On success: at the estimate, commanded, and the page leaves it there (so B2 and B3 take it as the hand-set depth: that is a new way for the depth they use to be set, by this routine rather than by a hand, and it is still a belief). On any failure of the scan or of the verify step: the **restore move to `z_ref`**, the depth the operator set. On a stop, a cancel, a camera refusal or a pose mismatch in the middle: **wherever the last SENT move left it**, which the page's text states as a belief, and which can be as deep as the bottom of the window (up to `z_ref` + 1.0 mm); nothing can be sent from the service to bring it back, and the effect of `106r` on a lift is unproven.
5. **A detection-free score and a live route.** The score (`vision_core.focus_stats`, a structure-function difference of two lags over the central 60 % of the raw frame divided by mean squared) needs no tip detection, so it works where the detector does not. `GET /api/v2/focus` returns it for the monitor «پایش تیزی» so the operator can focus **by hand** when no tip is detected. That route sends nothing and moves nothing.

**What it does NOT claim.**
- **No measured focus depth.** The depth it finds is the depth at which a number computed from camera frames peaks (the study behind the number used simulated frames only), and a Z height is a belief on this machine. Whether the peak of the score is the tip's face or another plane in the picture (a ring, the nozzle body) is not known: a simulated second plane in focus nearer the top of the window than the tip face produced a wrong peak in 12 to 33 of 51 alignments and the verify step does not catch it (stated in `docs/camera-integration.md`, section «فوکوس خودکار نوک نازل»). **Read the curve; do not trust the peak.**
- **No measured depth of field of this lens, and no measured distance between the focus depth and the bottom camera's window.** The existing decision (`AXES_WINDOW_DOWN_MAX_MM = 1.0`) is carried forward as it stands; this routine does not make it a measurement.
- **No safety function.** Nothing here limits, detects or stops a Z move. The window is a rule that THIS code obeys and that the page's validator checks again before it sends an op; it is not enforced by the head board, the drive or any controller.
- **The standing residuals hold for every Z move this routine sends, stated and not softened:** the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; Y1/Y2 racking is undetected; no controller or drive enforces a travel limit (the soft limits are host-only, relative to this session's datum, and this routine does not even use them for Z); the head and gantry boards acknowledge nothing, so every Z height here is what was SENT, and no software stop is known to reach a Z lift (the effect of `106r` on a Z lift is unproven). **A nozzle this routine leaves down stays down until somebody raises it.**
- **No retry that hides a refusal.** A depth whose frames do not settle (`not_settled`, `what: "focus"`), a dark frame, a stale camera, a gantry that is not where it was begun: the run ends there, and the nozzle is where the last sent move left it. The Persian text says which check blocked, the numbers, what clears it, and where the nozzle is, as a belief.
- **`detail.direction` ('up' / 'down') on a peak-outside-the-window failure is a hint** (simulated: 6 of 60 below-window cases came out labelled above-window). **Nothing moves on it.**
- **`focus_exposure_unstable` is a DECISION:** the mean of the picture may change by at most 15 % over the depths of one scan. The study simulated ±10 % between frames; nothing larger was simulated and the real drift of this camera is unknown.

**What the tests are meant to cover** (the real figures are in «As built» below). The metric and the scan rule as a port of the reference with its mutants (`scripts/test_focus_metric.py --mutants`); the planner and the session on a simulated rig (`scripts/test_camera_v2.py`, a rig whose Z has a known focus depth and a known defocus width): the peak found within 0.05 mm of the rig's truth for three defocus widths and for a peak in the top and bottom third of the window; **every fail reason; the restore after every failure; the descent monotone and stopped after two falls; the first move UP; no `moveto` and no `r` ever planned; the other nozzles raised first; `max_z_moves` never exceeded, also under a hostile rig;** the refusals at begin; the live route; the verdict passed through the finish; and the wire contract (`scripts/fixtures/focus_session_contract.json`) in both directions. The page's checks of the same envelope, and the replay of the service's real answers through the real page against a model of the server's Z guards, are in `scripts/test_vcal_page.mjs` (see «As built», item 8). Every docstring that plans or decides a Z move is checked for the standing residuals, word by word.

**Not verified (the part that is true whatever the tests say).** No frame of the real machine was ever seen: every number about the score, the noise, the fall rule and the peak error is from a synthetic scene rendered for the study. No datagram or request went to any machine address; the rig is the author's model. Exposure behaviour, the lens's depth of field, backlash in the lift, the lift's real travel for a commanded step and the reading (b) of the owner's second photo (the small bright ring is the tip and the large dark disc a defocused body) cannot be excluded. **The first real run is hamed's: speed level 1, a hand on the E-stop, and the curve read before the peak is believed.**

**As built (the same day, when the Python side was finished; nothing above is softened by this).**
1. **What was built is what the list above says.** `vision_session.focus_params`, `focus_envelope`, `focus_move_ops`, `plan_focus` and `FocusSession` (session kind `focus`, `disposition = "report"`); `vision_core.focus_stats`, `focus_depth`, `FocusScan` and the rules around them; `camera_service` `GET /api/v2/focus` and a noise-aware settle for `what: "focus"`. The plan holds only `light`, `z`, `wait` and `measure` ops of the chosen nozzle (and the raises of the others): no `moveto` and no `r`. Every re-plan goes through `FocusSession._checked` before it is returned (a whole number of Z steps, inside the window, one step below the last sent depth for a scan step, one move up for the estimate, the hand-set depth for a restore, and never more than `max_z_moves` z ops of the nozzle); a violation aborts the run with `focus_move_budget`, the nozzle where the last move left it.
2. **The tests, as run on 2026-10-23 (by hand: the Python suites are not in CI).** `scripts/test_focus_metric.py --mutants` 19 tests and 25 mutants, all caught; `scripts/test_camera_v2.py` 321 checks (258 before, 63 added in its new section 9); `scripts/test_vision_core.py` 156 checks (155 before; the one added reads the residual words in the docstrings, below); `scripts/test_tip_select.py` 32 (unchanged); `node scripts/test_vcal_page.mjs` 876 checks (441 before). All the Python ones pass under Python 3.13.16 with OpenCV 5.0.0 **and** with OpenCV 4.10.0, and the page test passes under Node 22; the three Python suites that do not import numpy or OpenCV (`test_evidence_archive.py`, `test_journal_service.py`, `test_journal_store.py`) also pass under Python 3.8.20, which has no numpy or OpenCV and so can run nothing else here. Each changed `.py` parses with `ast.parse(..., feature_version=(3, 8))`: that is a syntax check, **not** a run on a 3.8 interpreter. No existing check was changed or loosened; every edit to the existing test files is an addition.
3. **Do the new tests fail when the code they guard is wrong?** 80 hand-made one-line defects (each in a copy of the repository, never in the tree) were run against them: the move budget never checked, a scan step that may skip a depth or go below the window, another nozzle's op or a `moveto` let through, a restore to any depth, an estimate deeper than the deepest depth scanned or above the top, no raise of the other nozzles, a first move DOWN, the Z scale assumed to be 100, a waiting time that does not grow with the distance, the wait before the move, the verify that always passes, no restore after a failure, a dark picture scored, a session left alive after its report, and so on. **78 were caught by a check that names the defect; 2 survived and are accounted for** (one is equivalent: the tip detector's settle-cause helper returns nothing for a focus result, so attaching it changes no answer; the other is a deliberate control, an extra alias for a route, that no check should notice). The full list is in the build report of this work, not in the tree.
4. **The residual words are checked, not just written.** `scripts/test_vision_core.py` reads the docstring of each of the sixteen functions that plan, bound, word, decide or end a Z move of this routine (`focus_params`, `focus_envelope`, `focus_move_ops`, `plan_focus`, `FocusSession`, `_checked`, `_scan_ops`, `_estimate_ops`, `_restore_ops`, `_accept`, `_after_depth`, `_after_verify`, `_fail`, `FocusScan`, `first_z`, `feed`) and fails if any lacks one of the six standing sentences (the single-channel E-stop that needs a person; no EDM and no guard interlock; racking undetected; no controller or drive travel limit; no stop proven to reach a Z lift; the effect of `106r` on a Z lift unproven) or one of the eight words (single-channel, needs a person, EDM, guard interlock, racking, travel limit, acknowledge, 106r). Eight mutants that remove one of them from one of these docstrings are each caught, by the name of the function they were taken out of. The survey made for that census found five of the sixteen with no docstring at all, and `FocusScan` without the «no software stop is proven» sentence; they have them now.
5. **One decision made while building (open for hamed).** `GET /api/v2/focus` is **not** held to a calibration record's camera or image size (it reads its frames with the identity check off, as every session does). With the check on, an active bottom map whose camera or size no longer matches made the monitor answer `camera_changed` / `image_size_changed`, and the monitor is the tool meant to work when nothing is calibrated. The cost is that the number it shows is not tied to any record; it is a number for a person to read, and nothing stores or acts on it. The tip route, which does need the record, still refuses, and a test pins both.
6. **What the tests are, exactly.** A rig (`scripts/vision_synth.py` `FakeRig`) that the author wrote: a bright ring with a known focus depth and a known blur per mm, rendered with the author's noise. The service is driven in-process through `v2_dispatch` (the test file opens no socket by its own rule), so the HTTP layer is not exercised by these tests. The wire contract is compared with `scripts/fixtures/focus_session_contract.json` in both directions, except for the keys the service adds (listed in the test, additions only) and two keys of the fail answer that the service fills where the fixture says null (`result.reason`, and `result.verify` on `focus_verify_failed` only).
7. **Still not verified, because it needs the machine.** Any frame of the real bottom camera and the real lens's depth of field; the distance from the focus depth to the camera's window (the 1.0 mm decision is carried forward, not measured); exposure behaviour while the nozzle moves; backlash and the real travel of a Z lift for a commanded step; whether the peak is the tip's face or another plane; reading (b) of the owner's second photo; what a stop does to a Z lift (`106r`); and how the page behaves with the live service over HTTP and in a browser (see item 8 for what was run). **The residuals listed above are exactly as they were: this work adds a routine that moves a nozzle and fixes none of them.**
8. **The page and the service were reconciled and the fit is proven by test (integration, same day).** `scripts/fixtures/focus_service_answers.json` keeps the real answers of the camera service to the requests the page sends, recorded from the simulated rig (`scripts/test_camera_v2.py` fails when it is out of date; `FOCUS_REGEN_WIRE=1` rewrites it), and `scripts/test_vcal_page.mjs` replays them through the real page code. It checks that every op the Python plan emits is one the page executes with exactly its fields; that every reason code the service answers (19) has Persian text; that every field the page reads from the envelope, the live lines and the finish is in the real answers; and that the page's defaults are the params the runs were made with. The same replay runs against a model of the PowerShell server's guards, taken from `webui-server.ps1` (read only, not run by these tests): **every Z DOWN, the restore after a failure included, is refused unless the ZMC is connected, the gantry is idle and no feeder stroke is queued; a STOP refuses a Z in both directions and the lamp ON; an unhomed nozzle is refused in either direction; no Z outside 0 to 42 mm; the timing model is 300 ms + 100 ms per mm and `assumed`.** Findings: none of the recorded plans is refused by that model, and the plan's waits are not shorter than the model's. What the server **would** refuse, and what follows: under a STOP the lamp's ON is the first command and nothing is sent; a deeper step or **the restore to the hand-set depth (a move down, because the scan's top is above it)** is refused when the ZMC is lost, the gantry moves or a feeder stroke is queued, and then **the nozzle stays at the last depth sent, up to 1.0 mm below the hand-set one, and the page says so**. This is a proof between two pieces of this repository's code: the answers are from the author's rig, the server model is the author's reading of the server, no browser loaded the page, and no datagram or request went to any machine address. 37 hand-made defects were run against the page's new checks (in a copy of the tree, never in it): 36 were caught by a check of the replay, the contract or the server model; **1 survived the new checks** (the verify figure of `focus_verify_failed` read from `score` where the page reads `got` first; on the real answers `got` and `verify.score` are one number, so the new checks cannot tell, and the older synthetic case that gives the detail alone does catch it). Making the first run of these tests honest also found that they threw instead of failing when a focus run ended early, which hid every later check; they now fail by name. The standing residuals are exactly as they were: this reconciliation proves two pieces of code fit and adds no safety function.

**Review round (the same day, after an adversarial review of this commit; the account of what was wrong was written before the fixes, as the standing rule asks, and the figures of item 9 were filled in when the round was done).** Four reviewers (Z safety 5 findings, optics 7, page 18, test quality 9) read the commit and each of the 39 was re-run by a second reader: 34 stood and 5 did not (item 8). All 34 are answered; three of them (Z safety F4 and F5, page F14) by a stated decision, a disclosure or a corrected wording rather than a change of behaviour, and two of the answers leave a larger fix open for hamed (items 1 and 2). Nothing in this round adds a safety function and none of the residuals above changes; what changed is what the operator is told before and after the run, one bound that was missing in the software, and two checks that were looser than the thing they guard. **Everything below is simulated: no frame of the real machine, no datagram to any machine address, no browser.**

1. **What the dialog promised was wrong for the most likely real failure (found major, fixed in the texts).** The confirm, the block's warn-note and the service's `left_at` text said that on a failure the nozzle returns to the depth the operator set, and named only STOP and cancel as the case where it stays. That is true for a verdict of the scan (flat, peak outside the window, low prominence, clipped, exposure, failed verify) and **not** for the ends in the middle of the run: a depth whose frames do not settle (`not_settled`, the owner's own photo-1 error), a stale camera, a gantry that is no longer where the run began, a refused or unanswered command, a lost service. Those send **no restore**; the nozzle stays at the last depth SENT, which can be as deep as the bottom of the window (hand-set depth + 0.5 mm at the defaults, never more than + 1.0 mm in the API), and the end text said so only afterwards. The three texts now separate the two cases, say that the nozzle may then be lower than the depth the operator set, and say that **a second run takes the depth the first one left as its own hand-set depth** (the reviewer repeated it on the real service: three runs that each ended `not_settled` at the last depth moved the third window 1.5 mm below the original depth). The page also keeps, in memory only, where the last run left a nozzle and says so in the next confirm. **Not done, and left open for hamed:** a restore sent by the page after a mid-run end. It would send a Z move after a camera or pose failure, and when the nozzle is above the hand-set depth it is a move DOWN, which the server refuses while the ZMC is lost, the gantry is moving or a feeder stroke is queued; it is a decision about the direction of a move, not a fix.
2. **A lost first UP datagram (found minor, disclosed).** The window and the 1.0 mm cap are on what is SENT. The server turns each absolute depth into a step count relative to its own belief, the boards acknowledge nothing, and the first move (up to 2.0 mm at the defaults) is the largest. If that one datagram is lost, every real depth is that much deeper than every belief: the real nozzle can reach hand-set depth + 2.5 mm while the dialog said «never more than 1.0 mm», and a run that ends in the restore leaves the nozzle 2.0 mm deeper than the page says. The confirm now states the size of the first move and this consequence, and the word «never» is gone. **Not built, open for hamed:** comparing the head's own position report with the commanded height after the first UP, before descending (the lift reports its position, `docs/udp-protocol.md` §10.19; nothing reads it for a decision).
3. **A scene that gives no signal still runs the whole window (found minor, a decision, disclosed).** A flat, clipped or exposure-drifting scene is judged only after the last depth, so such a run descends 11 depths and sends 12 moves (2.5 mm of travel at the defaults) before the restore. **Decision: no early stop.** A picture clipped far from focus is normal and does not mean the tip will clip at focus, so stopping on it early would refuse runs that would have found the tip. The bound is the window and the move budget, both unchanged; the confirm now says that a bad scene still runs the whole window.
4. **A bound that existed only in the PowerShell host (found minor, fixed).** `focus_envelope` clamped the bottom to the hand-set depth + `hi` and never to the machine's deepest allowed depth (`z_max_down_mm`, 42 mm in the checked configuration), so for a hand-set depth above about 41.5 mm the confirm showed a bottom the server would refuse and the run ended in a generic refusal in the middle of the scan. The page now sends `z_max_down_mm` with the status of a focus begin; the service clamps the bottom to it (and refuses `focus_window_too_short` when less than two steps are left), the confirm states the clamped bottom, and the page checks it again. **That is the same host-only bound as before** (Move-NozzleZ still refuses a step past it; no controller or drive does).
5. **Two checks that were looser than what they guard (found minor, fixed).** The page did not forbid further scan steps after the estimate had been verified: a service that re-planned a deeper step after the verify (the real service cannot) was accepted up to the bottom and the move budget; the order scan, then at most one estimate and verify, then restore, is now enforced by the page (`focus_after_verify`). And the service's own whole-step check rejected a legitimate move at a Z scale whose 1/scale does not fit in six decimals (33.3, 128, 640 per mm; not 100), ending the run in the middle with no restore; its tolerance is now the rounding error the plan itself can introduce.
6. **Z scales that are not a multiple of 4 pulses per mm** make the page refuse the whole feature before any motion (its step of 0.25 mm is then not a whole number of steps); the shipped 100 pulses per mm is unaffected. Stated in `docs/camera-integration.md`.
7. **The rest of the round is wording, display and tests, no Z path:** a failed run showed two ⛔ marks, the progress line's total grew with every depth, the previous run's tip line stayed under a new verdict, the sharpness monitor kept a stale line and maximum, two shared texts spoke of a gantry in a run that moves none, the confirm named a gantry speed for a run that moves no gantry and did not name the Z wait that governs its waits, an «ok» whose own figures contradict it is now refused by the page (`focus_ok_inconsistent`), the exposure statistic counted frame-to-frame jitter as drift, and the live monitor called a score below its own noise «settled». Each has a test that fails without the fix.
8. **Rejected as stated by the second readers, with the reason on record:** a comparison of the reported Z with the commanded Z cannot detect a lift that did not move, because the status Z IS the commanded belief (the server records it even when the frame never left); the `focus_no_signal` / `focus_flat` mapping already gives different reasons and different texts; a quantised step is already what the plan, the clamp and the dialog carry (the page refuses a scale where it differs); `t11_settle_rule` is a test in `scripts/test_focus_metric.py`; and a stage whitelist in the page's re-validation is redundant with the check in front of it.
9. **How the fixes were proven, and the figures (all simulated).** Every fix has a test that fails without it: each was run against a defect made on purpose, in a copy of the tree and never in it. Page: 42 defects, 40 caught at once; 2 survived (the host's depth limit being forwarded with the begin of every kind instead of a focus begin only; the wording of `focus_window_too_short` for a window the host's limit cuts to less than two steps) until a test was added for each, and all 42 are caught now. Service and core, against `scripts/test_camera_v2.py`: 20 defects, 19 caught at once; the 20th (rounding the host's depth limit to the step above it instead of below, so that the bottom could be one step deeper than the limit the host enforces) **survived** until a boundary test was added, and is caught now. The residual-docstring check (`scripts/test_vision_core.py`) no longer relies on a list kept by hand: it finds, by `ast`, every function that builds a Z op or decides a Z move and every public method of the scan, and 6 defects of that discovery (a stripped docstring, a function left out of the list, a new function that builds a Z op, a new function that calls the planner, a new public method of the scan, a dropped residual sentence) are all caught. `scripts/test_focus_metric.py --mutants` has 39 mutants (25 before), each caught by every test named for it: its runner used to pass when any one named test failed, which hid that the `n_fall` default was pinned only by a constant. Counts, run under Python 3.13.16 with OpenCV 5.0.0 and again with 4.10.0 (all pass): `test_camera_v2.py` 340 checks (321 before this round), `test_vision_core.py` 159 (156), `test_focus_metric.py` 22 tests (19), `test_vcal_page.mjs` 948 (876), `test_tip_select.py` 32, `test_page_journal.mjs` 383, `test_run_page.mjs` 423, `test_teach_page.mjs` 328 and the other page and journal suites unchanged. Each changed `.py` parses as Python 3.8 and the journal tests pass on it (that interpreter has neither numpy nor OpenCV, so nothing else ran on it). **Not verified:** everything above is the author's simulated rig and a Node harness with a fake `fetch`; no browser loaded the page; the PowerShell host was not run (`webui-server.ps1` is untouched by this round); no frame of the real camera was scored and no datagram or request went to a machine address. **The standing residuals are exactly as they were: the single-channel E-stop that needs a person; no external device monitoring; no guard interlock; no controller- or drive-enforced travel limit; racking (Y1 against Y2) undetected; boards that acknowledge nothing, so every Z depth is a belief; and the unproven effect of `106r` on a Z lift. This round fixes none of them and adds no safety function.**
10. **What the entry above says that this round corrects (left as written, corrected here).** (a) The `focus_exposure_unstable` bullet describes the first statistic (the mean of the picture may differ by at most 15 % between depths, taken as the largest minus the smallest); that range counted frame-to-frame flicker as drift, and the check is now the **trend** of the means (a fitted line, first depth to last, at most 15 % of the average) and, separately, their **jitter** round that line (at most 50 %); both limits are decisions and the real lamp's flicker is unknown. (b) The «6 of 60» figure in the `detail.direction` bullet was observed once in a simulation whose script is not kept in this repository; no test reproduces the count. (c) Item 4 of «What is added» says the nozzle is restored on a failure of the scan or of the verify step, which is exact; it is **not** restored on the ends in the middle of a run, and until this round the dialog did not say how likely those are (item 1). (d) «The bottom is `z_ref` + `hi`» is now also cut at the host's deepest Z when the status carries it (item 4); that limit is still a rule of the PowerShell host and of this code, not of a controller or drive.

## 2026-10-23 (step 22, owner's decision) — a manual gantry move (`/api/jog`, `/api/moveto`) runs the head reset first when a nozzle believed down blocks it, and is refused, with nothing sent, while any vacuum is believed on

**What changed.** Owner (hamed, 2026-10-23, decision card answered at 22:54 UTC): before a gantry move that a nozzle believed down blocks, the head reset runs first. `Invoke-RaiseNozzlesForMove` now does that for the manual routes only. When `Get-NozzleTravelProblem` would refuse (a nozzle believed down, a move beyond the 2 mm total allowance), it runs `Invoke-HeadInit` (eight parameter frames, `00<n>q` to every nozzle, `101w`, up to 30 s for `P`), and the move runs only when no nozzle is still believed down. The refusals and their codes: `raise_would_drop_part` (a vacuum believed on: no reset is sent), `raise_head_reset_failed`, `raise_still_down`, and the STOP and arm refusals. `Start-GantryMoveTo` takes the switch `$raiseFirst`, passed only by `/api/moveto`. The cycle executor, the feeder visit, the bottom camera and `/api/park` pass nothing and refuse as before.

**Residuals, as they stand after this change.**
- The vacuum guard reads the server's **belief** (`machineState.valves`). A part on a nozzle whose valve the server believes off is not protected, and a head reset switches off every vacuum frame it sends, so such a part would fall during the reset.
- A nozzle is raised only as far as its home sensor reports it. The head board acknowledges nothing except its `z<n>` reports and `P`; a lift that did not move but was reported home is not detected.
- Each refused attempt waits up to 30 s for the reset and sends 17 head frames (8 parameters, 8 vacuum-off frames, `101w`). With a silent head board every attempt times out, and attempts are not rate-limited.
- Park, the bottom camera, the feeder visit and the cycle still refuse a nozzle that is down. Only a manual jog or move raises it.
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the effect of `106r` on a Z lift is unproven.

**Not run on the machine.** The offline cases in `scripts/test_interlocks.ps1` (the raise, the vacuum refusal, the reset failures, `/api/moveto`, the cycle's call without the switch, and the STOP refusals) pass, and disabling the vacuum guard makes two of them fail. The first on-machine test of a raise is hamed's, with a hand on the E-stop.

## 2026-10-24 (owner's decision) — a manual gantry move (`/api/jog`, `/api/moveto`) raises a nozzle that is believed down by the top button's own Z UP, not by a head reset; the vacuum guard stays; the raise reads the server's belief of each height, not the home sensors (the vacuum-guard question was answered later the same day, see the entry below; open for hamed: whether a nozzle moved outside this software needs a protection)

**What changed.** Owner (hamed, 2026-10-24, 00:21 and 00:22 UTC, answered in words on the decision card: the top button) replaces the head reset he chose on 2026-10-23. He asked why the reset ran when the operator's own button raises a nozzle however far it has come down, and that button is now the rule. `Invoke-RaiseNozzlesForMove` sends, for each nozzle the server believes down, the same Z UP as the ▲▲ button (`/api/head/z-to?mm=0`) and the production cycle (`cycle.ps1`, `z_up`): `Move-NozzleZ` to the believed top. It then waits, serving STOP requests, until each raised nozzle's busy window has passed (30 s at most). The move runs only when no nozzle is still believed down. `Invoke-HeadInit` is no longer on this path, and the refusal `raise_head_reset_failed` no longer exists. The refusals are now `raise_would_drop_part` (kept, see below), `raise_not_sent` (a Z frame refused, or not sent from this PC) and `raise_still_down`. A STOP that arrives during the raise is reported as the STOP, and the STOP is checked before the still-down test, so a wait that a STOP cut short is not reported as a nozzle still down. The cycle executor, the feeder visit, the bottom camera and `/api/park` still pass nothing and refuse as before. The 2026-10-23 entry above is kept as the record of the head-reset version, which this entry supersedes for the manual raise.

**Residuals, as they stand after this change.**
- ⚠ The raise goes to the server's **belief** of each height. A nozzle moved outside this software (from the drive keypad, from ASDA-Soft, or by hand) while the server believes it up is not raised, so it can stay down while the gantry moves. The head reset this rule used until today read the home sensors and would have covered that case. The owner chose the top button; this difference is recorded here so that the choice is on the record, and the owner has not yet confirmed that he weighed it.
- ⚠ The vacuum guard is kept: a vacuum the server believes on blocks a manual move (`raise_would_drop_part`, nothing sent). The reset that made the check necessary is no longer used. Whether a manual move may carry a held part was the owner's decision, taken later the same day: it may not (see the entry below).
- ⚠ The raise is confirmed only by its frame leaving this PC and its busy window passing. A lift that did not move is not detected, as before, and the effect of `106r` on a Z lift is unproven.
- ⚠ A raise that is refused part-way (`raise_not_sent`) leaves the nozzles already raised in that call up. The gantry does not move.
- ⚠ A STOP during the wait ends the wait at once. The nozzle may still be mid-move, and the answer is the STOP, with no MOVE sent.
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing except their `z<n>` reports and `P`.

**Not run on the machine.** The offline cases in `scripts/test_interlocks.ps1` and `scripts/test_head_commands.ps1` cover the raise, the vacuum refusal, the not-sent and still-down refusals, the STOP during the wait (f2 and f3), `/api/moveto`, and the cycle's call without the switch. None of it has run on the machine. The first on-machine raise is hamed's, with a hand on the E-stop.

## 2026-10-24 (owner's decision, later the same day) — a manual move with a vacuum believed on stays refused; a manual move does not carry a held part

**What changed.** Owner (hamed, 2026-10-24, 00:50 UTC, decision card tapped "نه، رد بماند": "No, keep refused"): a manual jog or move is refused, with nothing sent, while any vacuum is believed on. This settles the question the entry above left open. The code is unchanged by the decision: `Invoke-RaiseNozzlesForMove` returns `raise_would_drop_part` before any frame leaves this PC. The refusal text says what clears it: close the vacuum first, which releases the part on that nozzle, then move.

**Residuals, as they stand after this decision.**
- ⚠ The guard reads the server's belief of the valves. A part on a nozzle whose valve the server believes off is not protected. This was already true and is unchanged.
- ⚠ The only way to move a manual gantry move past a held part is to release the part first. That is the owner's choice and it costs the part.
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected.

**Not run on the machine.** The refusal is covered by `scripts/test_interlocks.ps1` (disabling the guard fails its cases). The first on-machine test is hamed's, with a hand on the E-stop.

## 2026-10-24 (startup checklist, review) — during a homing or other wait the checklist's GET is answered, and the busy gate lets the same read through while a run runs; a STOP is still taken first and never refused; nothing is written and no state changes

**What changed.** Two changes to the busy path, both for the read-only checklist (`GET /api/setup/status`, `docs/SETUP-STATUS.md`).
1. **The homing and other waits (`Test-StopRequested`).** The stop poll used to refuse every request that was not a STOP as busy. It now answers a GET of `/api/setup/status` with the checklist and keeps waiting, as a status poll is answered. A STOP is taken first, as before, and is never refused. Every other request is still refused as busy, and that refusal is still journaled. The checklist is not journaled.
2. **The busy allowlist (`$readOnly` in `Get-RunBusyRefusal`).** While a run is running or pausing, the checklist is let through in any letter case, as the other reads are. `/api/jog` and every other state-changing route are still refused as busy. In the queue's terms (`Test-IsReadOnlyRequest`) the checklist is a read, so a STOP does not supersede it.

The checklist reads the server's memory and small files: the calibration file, the feeders, the cycle, the job, `production-counters.json`, and the air-run ledger `air-runs.jsonl`. The ledger is the one of these that grows: one line for each completed air run. It is read incrementally: the server keeps the count of the bytes it has read and a SHA-256 of them, and a read checks that those bytes are unchanged and parses only the lines added since (`Read-SetupAirRuns`). The count is taken once when the server starts, so the first answer during a run is incremental. A later full count happens when the ledger changes under the server (a hand edit to a line already counted, a file that got shorter, a file replaced with different bytes), or after a ledger that was missing or unreadable; that count runs inside whatever answer is being served. On pwsh 7 (`scripts/test_setup_status.ps1`, section L2) a first read of 2 000 lines took 112 ms, and a read after one appended line took 1 ms for about half a megabyte. A full count of a 20 000-line ledger is extrapolated at about a second; that figure is not measured. These figures are from one pwsh 7 run, which the suite prints and asserts only as bounds. The checklist does not read `production-log.jsonl`: that file grows without limit, and reading it inside the stop poll would delay a STOP. Section L walks the calls the checklist and the wait make, by function name, and checks that none of them names the log (calls made through a variable are not followed). Section L also times the answer with a log of 20 000 records: 18 ms on one pwsh 7 run. That is the answer's time because the answer does not read the log, not a bound the wait relies on. None of this is measured on Windows PowerShell 5.1.

**Residuals, as they stand after this change.**
- ⚠ A STOP that arrives while the checklist is being answered is taken at the next poll, which is after that answer is written. The delay is the time the answer takes. For the ledger that is a read after one appended line of about 1 ms at half a megabyte (section L2, one run), plus the lines added since; the file is hashed in full on each read, so the steady cost grows with the file's size. A full count, after one of the changes listed above, parses every line: about 0.06 ms per line on pwsh 7 (112 ms for 2 000 lines, one run). Nothing bounds that delay, and it is not measured on Windows PowerShell 5.1. Nothing else in the stop path changed.
- ⚠ The checklist holds nothing: it does not hold the gantry, a nozzle or a valve, and nothing in it stops or delays a move. A "done" says a record exists in the server's memory or files, not that the machine is in that state.
- ⚠ The run counts come from `production-counters.json`. They decide the dry run only when `air-runs.jsonl` holds no complete air run: then a reset of the counters can take the dry run from `partial` to `missing`. A complete line in the ledger shows the dry run `done` whatever the counters say, and `/api/production/reset-counters` does not touch the ledger. This changes what the operator sees, not what the machine does.
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a Z height and a vacuum are beliefs; the effect of `106r` on a Z lift is unproven.

**Not run on the machine.** The offline cases in `scripts/test_setup_status.ps1` (sections J, K, L and L2: the wait's answer, the refused jog, the log that is not read, the time bounds, the incremental ledger read), `scripts/test_cycle_sim.ps1` (section 13 and 13c: the ledger is written by the executor alone, and a run end that throws still leaves its line), `scripts/test_run_busy_allowlist.ps1` (the reads are the gate's own list, parsed from `Get-RunBusyRefusal`), and `scripts/test_run_page.mjs` pass offline, and nothing was run against the gantry. The first on-machine check is hamed's, with a hand on the E-stop: open the checklist during a homing wait, and press STOP to confirm the homing stops at once.

## 2026-10-24 (production-cycle plan step 2) — a tape pitch test: N feeder strokes commanded one at a time at the feeder's own pace, the operator's ruler reading is recorded, and a pass is judged against an assumed limit of 0.10 mm per stroke

**What changed.** A new feeder test, in the Feeders tab's card «آزمون گام نوار» (`fdhPitch`). **«فرمان ضربه‌ها»** sends the selected feeder N strokes (10 to 200), one `/api/feeder/advance` request at a time, each answered before the next and separated by the stroke's own length (two stroke intervals, the feeder's settle time and 100 ms). A stroke the server refuses, an answer that does not come, or a STOP ends the run there; a run that did not send all N is not recorded. **«ثبت اندازه و بررسی»** sends the count, the tape's pitch from its label and the distance the operator read with a ruler. The server (`Invoke-FeederPitchRecord`, `Get-FeederPitchVerdict`) computes the cumulative error `measured - N x pitch` and the error per stroke, judges it against `0.10 mm` per stroke, and writes seven `pitch_*` fields into `feeders.json` (`docs/CYCLE-DATA.md`). The journal records the test as `config.changed` (`what = feeder_pitch_test`) and counts each commanded stroke (`strokes_cmd`). The setup checklist's `feeder_pitch` stage counts a feeder only when its `pitch_ok` is the boolean `true` (`docs/SETUP-STATUS.md`, row 15).

**What the test does not show.** ⚠ The tape pitch is read from its label and the distance from the operator's ruler; **the server does not see the tape move**, because the gantry board acknowledges nothing and this software reads nothing on the tape. A pass says the operator measured the tape advance as within the limit after N commanded strokes. It says nothing about the feeder's behaviour on another run, nor about the pick.

⚠ **The limit is an assumption.** `0.10 mm` per stroke is the value in force (`pitch_limit_mm`, shown on the card as «حد پذیرش ۰٫۱ mm به ازای هر ضربه فرض است و روی این ماشین اندازه‌گیری نشده است»). It was chosen to be checked, not measured: no tape on this machine has been measured against it. The owner must confirm or replace it before the stage can mean anything.

⚠ **The strokes are pneumatic, not gantry motion.** The test has no `data-motion` and moves no axis. It does command the feeder's tape, which is a physical movement, so the test needs the machine armed and a hand clear of the tape and the feeder. The page refuses to start a run while another request of the card is in flight, and a STOP of the page ends a run before its next stroke (a stroke is not sent after a STOP has been pressed during the pause before it).

**Residuals, as they stand after this change.**
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing, so a feeder stroke is a command and not a seen movement; the effect of `106r` on a Z lift is unproven.
- The server cannot tell a run this page sent from a count typed into a script. The page refuses a record unless it sent exactly that count to that feeder, and the journal shows the strokes commanded; the checklist does not check who wrote a record.

**Not run on the machine.** `scripts/test_feeder_pitch.ps1` (the verdict, the refusals by name, the record and its file writes, the read-back, the shape of the new fields, the tally, the route), `scripts/test_setup_status.ps1` (section P: the stage's five cases, and the full-machine counts), and `scripts/test_teach_page.mjs` (section 9: the run's count and spacing, the held run, the refusals, a STOP in the pause between two strokes, a lost answer, and the escaping of a stored test) pass offline, and nothing was run against the feeders. The first on-machine check is hamed's, with the machine armed, a hand on the E-stop and clear of the tape: send 20 strokes to one feeder, measure the advance with a ruler, record it, and say whether the limit is right.

## 2026-10-24 (production-cycle plan step 3) — a measured-placement report: the operator's points against the saved job's CSV, with two limits he states, recorded in test-placement.json; it compares and records, and moves nothing

**What changed.** A record, not a control. `POST /api/test-placement/measure` takes the operator's point for each part the job's page places, and the two limits he states on the card (0.10 mm and 0.5 degrees by default). It compares each point with the job's CSV x and y (and rot, where a rotation was read), writes `test-placement.json` with the job's sha256, and journals one `config.changed`. `GET /api/test-placement/report` reads the comparison back. The checklist's `test_placement` stage is `done` only when every part is measured for the saved job and within its limits; otherwise `partial` or `missing`. The card is in «⚡ اجرای خودکار», above the production counters. Nothing in this change sends a frame, a ZMC command or a motion, and nothing stops or starts a machine.

**What the report does not show.** ⚠ The server reads nothing on the board. Every point is typed by the operator from a ruler or a camera reading, so a pass is as good as that reading. The job's x and y are board coordinates from the CSV; whether they map to the machine's is the top-camera calibration's business, and this record does not check it. ⚠ **The two limits are assumptions, not measured on this machine.** No placement accuracy has been measured against 0.10 mm or 0.5 degrees. The owner must confirm or replace them before a pass is taken as a result. ⚠ A pass is a claim about the points typed, for the job whose bytes are hashed in `job_sha256`: a job saved afterwards makes the stage `partial`, and the record does not show which machine state produced the placement. A placement made under another datum is not detected here.

**Residuals, as they stand after this change.**
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of `106r` on a Z lift is unproven.
- New, and small: a file the checklist reads as evidence can be written by anyone who can reach the server, and nothing checks who typed the points. It is a record of what was entered, not a witness to the placement.

**Not run on the machine.** `scripts/test_test_placement.ps1` (the angle between two rotations, the report and its summary, the CSV and its refusals by line, the job's parts, the measurement refused by name with nothing written, an accepted write read back and journalled once, the view, the stage, the shape the reader accepts, the route and the busy gate); `scripts/test_setup_status.ps1` (the stage in the checklist: the no-job, no-measurement, partial and done cases, the full-machine counts, and a measurement written for the saved job); `scripts/test_teach_page.mjs` (section 10: the card in the runner tab, its read on opening, the measurement sent once with its limits, the refusal by name, the job changed, no job saved, and a second press while one is in flight). These run the server functions and the page against fixtures. None of them ran a board, a ZMC, a UDP frame, or a motion, and none ran on Windows PowerShell 5.1.

## 2026-10-25 (production-cycle plan steps 4 and 5)

**Scope.** This part covers steps 4 and 5. Step 4 is first; step 5 (the ruler window check and the hand readings of the gauges) follows it.

**What changed (step 4).** A record, not a control. The four-point runout test in the calibration tab also gives a phase: the direction of the nozzle tip's offset from the R axis at R = 0, from the same four points, as an angle in (-180, 180] to 0.1°. It is written to the page's table copy as `runout_phase_deg`, next to `wobble_um`, shown in the table and on the result line, and saved only by «💾 تایید و ذخیره کالیبراسیون» (see «The save», below). `POST /api/calibration/save` accepts `runout_phase_deg`, and the B3 angle `wobble_phase_deg`, each absent, null, or a finite number within 360, and refuses anything else with nothing written. The checklist's `nozzle_theta` stage is `missing` when no fitted nozzle has a phase, `partial` when some do, and never `done`. Nothing in this change sends a frame, a ZMC command or a motion. Nothing applies the phase to a rotation: the rotation commands are unchanged, and rotations still start from zero. The sweep reads a point only from an online camera whose offset is no older than 1.5 s, the camera service's own stale limit; a stale, offline or missing reading is not a point, and the count of such readings is said on the result line. A refused turn to any of the four angles ends the test as `aborted`, reason `rotation_refused`, with no camera read after the refusal; a refused return to zero records the test `failed` with reason `rotation_refused` and stores nothing. The phase is given only when the four points lie on one circle about their mean, the radii agreeing to a coefficient of variation of 0.25 (an assumption); otherwise the wobble is written and the phase is null, with the reason on the page and in the record.

**Two writers, one field, then two keys (corrected 2026-10-25).** The first version of this change, never pushed, put the four-point phase in `wobble_phase_deg`, the field the B3 axis session writes through apply-offsets (`propose_offsets` in `vision_session.py`). The two angles differ in frame and in R (the B3 value is the axis-minus-tip vector in machine mm at the R of the session's first view), so the checklist could count a B3 value as a zero theta. The owner chose a separate key (2026-10-25, decision card): the four-point phase is `runout_phase_deg`, and `wobble_phase_deg` is left to the B3 session. Whether the B3 writer should keep writing that field at all is still an **owner decision, not taken here**. ⚠ The sign of the B3 angle is also unsettled: the comment at `vision_session.py:1714` (in `nozzle_axis`, whose result `propose_offsets` writes out) says tip minus axis, and the expression on that line, `a[None, :] - W`, computes axis minus tip.

**The save.** The four-point phase reaches the file only through «💾», which saves the selected nozzle and no other. It refuses unless the selected nozzle is the one on the bottom camera, re-derives that nozzle's offset from the current gantry position (after a confirmation), and marks it calibrated. A phase held on the page for another nozzle is not kept by that save, and the table is reloaded after it; the same holds for an unsaved wobble figure of another nozzle, which predates this change. A phase on the page that is null is posted as null, so a test that found no direction clears the file's old phase. The B3 angle is not copied from the page: the save starts from a fresh read of the file, so the file keeps its own value.

**What the phase does not show.** ⚠ **The phase is not verified.** Its direction is in the frame of the dx and dy the camera service reports. How that frame sits against the R axis is not checked on this machine, and neither is the sign convention. A phase that looks right does not say where the nozzle will be when it is rotated. ⚠ **The 1 µm limit is an assumption.** A runout below 1 µm gives no direction. The figure was chosen, not measured on this machine. It is in the camera's µm, and the camera's µm-per-pixel scale (`MICRONS_PER_PIXEL`) is itself unverified here: the direction does not depend on that scale, but whether a runout is given one does. The journal's verdict says the camera scale is not verified; the result line does not repeat it. ⚠ **The provenance is a convention.** The page computes the phase from camera readings, and nothing in the file says so: the calibration page's four-point test writes it, and the save route checks only that it is a number within 360, not where it came from. Nothing checks it against the R axis. ⚠ **The R scale is assumed.** The four points are taken at the commanded angles 0, 90, 180 and 270, and a commanded angle is a true one only if the scale holds. That scale, 17.778 steps per degree (6400 per 360°), is not measured here; at a 10% error the points sit a few degrees off their angles, which moves the phase by a few degrees.

**Residuals, as they stand after this change.**
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of `106r` on a Z lift is unproven.
- New, and small: the save copies the page's four-point phase as the page has it, the same way the wobble figure is copied. If the page's table is older than a four-point phase written to the file by another route (an earlier four-point test), saving it puts the older value back, and an older null clears a newer phase in the file. The table is reloaded when the tab opens and after each save, which narrows that window and does not close it.
- New, and small: a four-point test that fails or is aborted leaves the table's previous phase in place, as it leaves the previous wobble figure, and the next save writes it.
- New, and recorded here: the R-axis angle is commanded, not measured. No rotation feedback is wired (register item 6, `UnverifiedRotationFeedback`), so the four angles of the test are the angles asked for, and the phase rests on them.
- Resolved 2026-10-25 (owner): the B3 axis session and the four-point test no longer share a field. Only the four-point test writes `runout_phase_deg`, and the checklist and the table read only that key. The file still does not record which test produced a value, and a B3 angle is never shown as a zero theta.

**Not run on the machine.** `scripts/test_calibration_file.ps1` (the save accepts an absent, a null, 359.9 and -90, refuses NaN, infinity, 400, 360.5 and text with nothing written, the conversion of an old file keeps a nozzle's runout phase and its B3 angle, and the comment above the save route names every standing residual and item 6); `scripts/test_setup_status.ps1` (section T and the B and C blocks: missing, partial, never done, the fitted nozzles only, the B3 angle counted apart, and the detail and action text); `scripts/test_runout_phase.mjs` (the function that computes the phase: a synthetic circle, order, scale, the range, the invalid points, the 1 µm limit at exactly 1 and just below it, the spread gate just under and just over 0.25, a point set that is not a circle); `scripts/test_page_journal.mjs` (the four-point sweep: stale, offline and missing readings are not points; a refused turn to 90° and a refused return to zero; the off-circle record; the wobble record's verdict; the table copy; and that the B3 field is left as it was); `scripts/test_vcal_page.mjs` (the table's phase column, the result line on nozzle change, the phase carried by the save body, the file's B3 angle kept against the page's copy, and no phase taken from the page for another nozzle); `scripts/test_setup_page.mjs` (the card's fixture). None of them ran a camera, a board, the ZMC, a UDP frame or a motion, and none ran on Windows PowerShell 5.1.

**What changed (step 5a, the ruler window check).** On a feeder's card the operator reads with a ruler the offset from the pocket centre to the working nozzle's tip, in X (right positive) and Y (forward positive, the sign of the jog buttons), and types the nozzle number and the two offsets into «پنجرهٔ برداشت با خط‌کش». The server takes the radius, judges it against 0.50 mm, and writes the result into that feeder's record in `feeders.json` (the `window_*` fields), with the feeder's taught X and Y at that moment, so a later teach makes the check stale. The route moves nothing and sends nothing. The setup checklist's `feeder_window` stage reads the result, and nothing else does: no run path reads `window_ok`. A failed check does not stop a run, and a passed one does not allow one. Whether a check should gate a run is an owner decision; this change does not make it. ⚠ **The 0.50 mm limit is an assumption**, not measured on this machine; it is written with every check, so a later change does not rewrite an old result. ⚠ **The server sees neither the nozzle, nor the pocket, nor the ruler.** The offset is the operator's reading, typed, and a wrong one is stored exactly as typed.

**What changed (step 5b, the hand readings of the gauges).** The operator types what the air gauge and the vacuum gauge show, with the unit printed on the gauge, into `gauges.json`: one reading per kind, the last one kept, with its time. The server reads no pressure input. The `air_pressure` and `vacuum` stages stay `not_sensed` whatever is typed; the typed reading appears only in their detail, as typed. Nothing is converted, judged or compared: there is no limit and no pass or fail. The units the server accepts are air `bar`, `MPa`, `kPa`, `psi`, `kgf/cm2`, and vacuum `kPa`, `mmHg`, `inHg`, `bar`, `psi`; these lists are a choice made here, not checked against the gauge faces. ⚠ **A typed vacuum figure is not the vacuum switch's state.** The ZSE30A switch is not yet wired to the controller this software reads, and the typed figure is not compared with the vacuum thresholds in `gdsj.txt` (156 and 150), which remain a blocking migration gap (`docs/CYCLE-DATA.md`).

**Residuals, as they stand after step 5.**
- Unchanged: the E-stop is single-channel and needs a person; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the effect of `106r` on a Z lift is unproven.
- New, and small: both records are typed by a person and stored as typed. Nothing in the server checks them against the machine. A wrong window check shows its feeder as passed on the checklist until that feeder is checked again or taught again, and it has no other effect.
- New, and a choice: the 0.50 mm window limit and the gauge unit lists were chosen, not measured. A looser limit counts a feeder as passed when the nozzle sits further from the pocket centre than intended.
- Not changed by step 5: the production cycle still does not read either record, so the window check and the gauge readings are shown, never enforced.

**Not run on the machine.** `scripts/test_feeder_window.ps1` (the verdict at and past the limit, the range and the refusals, the nine `window_*` fields with the taught X and Y, a refused record that leaves the file as it was, and a check that goes stale after a teach); `scripts/test_hand_readings.ps1` (the two kinds, their unit lists, the value range, the file's shape, the read-back and write refusals, and the other kind kept as it was); `scripts/test_setup_status.ps1` (the `feeder_window` stage and the detail of the two gauge stages); `scripts/test_run_busy_allowlist.ps1` (both new POST routes refused during a run and allowed without one); `scripts/test_teach_page.mjs` (the window card and the gauge card, and the request each sends); `scripts/test_setup_page.mjs` (the checklist's seven stages and its summary). None of them ran a camera, a board, the ZMC, a UDP frame or a motion, and none ran on Windows PowerShell 5.1.

**Owner confirmation (2026-10-25, PR #21 thread).** The owner (hamed) confirmed the 0.50 mm window limit as the working limit, and the two gauge unit lists as written in `webui-server.ps1` (air: bar, MPa, kPa, psi, kgf/cm2; vacuum: kPa, mmHg, inHg, bar, psi). This records a choice, not a measurement: the limit is still not measured on this machine, the gauge scales are still not calibrated, and the ⚠ notes above stand. Nothing in code changed for this confirmation.

## 2026-11-01 (owner's decision, not fitted) — the head board is lost and a Mitsubishi-clone PLC is decided as the head controller (NO-GO until G0 to G8)

**Status words used below.** CONFIRMED (with its source), INFERRED, GUESS, UNKNOWN, and MEASURED, which means measured on this machine or on this PLC; everything still to be measured is hamed's, at the bench. **As of this entry nothing about the PLC has been measured by anyone.** The only MEASURED figure below belongs to the old head chain, whose board is dead. Logged before `docs/HARDWARE-FINDINGS.md` §23, `docs/HEAD-PLC.md` and the notes in `CLAUDE.md`, as the standing rule above requires. Until this entry no document in this repository recorded the loss or the purchase.

**What changed.** Two facts and one decision. Nothing in the machine or the code changes with this entry; the three notes in `CLAUDE.md` that point here (two under the controller table, one after the "do not propose" paragraph) are the only other text written with it.
1. **The head board is lost.** CONFIRMED (owner's report, 2026-10-29; the burn report is kept outside this repository, at `/mnt/project-files/head-board-burn/head-board-burn-fa.md`). The vendor head board at `192.168.2.116:2000` (the twelve Z lifts, the twelve rotations, the 24 valve outputs, the purge) died on 2026-10-29, after the rotation motors had been swapped to SAMSR 1.8° motors. That swap is the only change reported before the failure. **The cause is UNKNOWN.** The board's firmware was never backed up (`CLAUDE.md`, 2026-09-12; `docs/commissioning-gates.md` Gate 3), and the parameters it kept in non-volatile memory, written at every reset (`docs/SAFETY-RESIDUALS.md:1778`), cannot be retrieved from a dead board by anything in this repository.
2. **A PLC was bought on 2026-11-01.** CONFIRMED (owner). Listing name `F3U48-30-16H-4AD-2DA-2T-USB-Ethernet` (仿三菱, an imitation of Mitsubishi; as listed by the seller, not measured: 16 pulse axes, 44 in, 28 out, Ethernet, GX Works2). **Decided as the head controller. NOT FITTED. NOT POWERED. Nothing is connected to it.** The head's present load is eight vacuum valve coils (`H103-DM`, 24 V), eight Z steppers, eight R steppers and the Z home sensors. Heads 9 to 12 cannot be added: they would need 24 axes.
3. **The decision is the owner's.** The controller replacement that `CLAUDE.md` says not to propose is now his own choice for the head. The gantry board and the ZMC are unchanged.

### What exists for this PLC: nothing that decides the head

- **UNKNOWN, and not found in any reachable source:** a manual, the maker's name, the pulse-header pinout and voltage level, the instruction list (how 16 axes with independent ramps are driven), the Ethernet protocol and its connection count, the state of every output at RUN to STOP, at power-up, at a CPU or watchdog fault and at loss of Ethernet, the scan time, and what is kept across a power cycle (the coin-cell footprint is empty in the owner's photo).
- Seller text and board silk ("16AXIS 400K", "Interpolation control") are marketing, not measurement. The only primary documents are for a genuine FX3U, which has 3 pulse axes at 100 kHz (Mitsubishi Electric's positioning page), so a 16-axis engine is the maker's extension with no Mitsubishi specification behind it. Every pulse, ramp, ack and watchdog behaviour has to be authored on an undocumented engine.
- **Opaque firmware again.** The project exists to replace vendor behaviour nobody could reason about with behaviour that can be proven (`CLAUDE.md`, "Why we are rewriting at all"). This controller is opaque in the same way, its maker is not named, and its firmware is probably read-protected (precedent from other clone families only).
- **Unauthenticated Ethernet.** Every candidate protocol (Modbus TCP, MC 1E, 3E) accepts remote writes without authentication, and 1E also remote RUN and STOP (INFERRED from the published designs of those protocols; this PLC's protocol is UNKNOWN). Anyone who can reach the head network can write an output. The head network stays isolated permanently, not only for first contact.
- **Not a safety device. No safety function is claimed.** No safety marking or component is legible in the photo (absence at screenshot resolution, not proof of absence). A heartbeat, a watchdog, a latched STOP or a refusal written in its ladder is an interlock inside an uncertified device and depends on the ladder, the scan, the pulse engine and the outputs all working.

### ⚠⚠ The head leg of every software stop reaches no device today

CONFIRMED against this worktree. This entry changes none of it.
- A software stop sends the head `106r` and, for each blow pair this server opened, `00<n+12>q` (`webui-server.ps1:8549` and `webui-server.ps1:8566`, inside `Send-StopBoardFrames` at `webui-server.ps1:8530`, which `Invoke-Stop` at `webui-server.ps1:8616` calls). The second stop door sends `106r` to the head too (`webui-server.ps1:8795`, through a copy of `Send-Head-Udp` made at `webui-server.ps1:7692`). A stop is never refused: it sends whatever the gate would answer (`webui-server.ps1:794-797`).
- `Send-Head-Udp` (`webui-server.ps1:813`) answers `$true` once the datagram is handed to this PC's network stack, and a datagram to a dead address is lost without an error (`webui-server.ps1:794-797`). So the stop records its head frames as sent, and **they reach no device**.
- A head command that moves or energises is refused by the arm gate, the stop gate, a head restart (`head_rebooted`), and the head gate, and the head gate is the only test that a head board exists: `Get-HeadReachableRefusal` (`webui-server.ps1:6876`) asks `Get-HeadBoardProblem` (`webui-server.ps1:876`), which checks that this PC's port on the head subnet is up and that the board answers an ICMP echo. A dead board fails the echo, so such commands are refused. That ping answers the network stack, not a lift or a valve (`webui-server.ps1:953`).
- ⚠ A PLC placed behind that gate unchanged would be tested by its network stack only (its ICMP behaviour is UNKNOWN), not by its ladder, its pulse engine or its outputs. The gate needs a different test before the PLC is trusted. That is a change to the host, not made here.
- A stop leaves vacuum as it is and drops no part (`webui-server.ps1:8444-8445`; this file `:4727`).

### ⚠⚠ What the E-stop removes on the head is UNRECORDED

The E-stop cuts motor power, not pneumatics (CONFIRMED, owner 2026-09-07; this file `:139-140`), and the gantry's motor power is what it is recorded to cut. On the head, nothing records which of these it removes: the stepper-driver supply, the valve supply, the vacuum pump (open since `docs/SAFETY-RESIDUALS.md:4738`), and whether a held part survives (open since `:4795`, item 8). **Whether a Z carriage holds or falls when its driver loses power is UNKNOWN** (Z self-locking is recorded nowhere). A falling Z can put a nozzle on a board or a feeder. A hand on the E-stop does not by itself protect the head until G0 (a) and (b) below are answered by measurement.

### ⚠⚠ A stop must reach three controllers; the gate is per command, and that gap stays open

A stop must reach three independent controllers over three independent links: the ZMC, the gantry board (`192.168.1.116:1000`) and the head controller (a dead board today, a PLC if fitted). Only the E-stop is known to reach all three. `smt-contract`'s arm gate (`smt-contract/src/machine_state.rs:284-296`, `ResidualsUnacknowledged`) and admission check (`smt-contract/src/degraded.rs:298`, `admits`) are **per command, not per link**. Nothing models "a stop was accepted by two of three controllers" (recorded 2026-09-26 (fifth), `:1053`). **That gap stays open and this entry does not close it.** A PLC makes three things sharper, all INFERRED from the design and none measured:
- The PLC leg is a network round trip into a scan of unknown length, so a stop's reach into it has no known latency.
- The PLC cannot see the ZMC. The rule that a Z DOWN waits for an idle gantry (`Get-NozzleZDownRefusal`, `webui-server.ps1:6493`) stays host-side, and a PLC "pulses done" would still be a commanded count, not a measured height.
- Holding a part would depend on two controllers and the E-stop wiring: valves on the PLC can release at a PLC fault while the pump, on the gantry board, keeps running; a pump cut leaves valves energised and the vacuum decaying.

### Output state at STOP is a decision first, then a measurement

The state a line takes at RUN to STOP, power-up, fault or loss of Ethernet is UNKNOWN for this clone. "All off" is not automatically the right target. On a sink output with a driver that disables on an energised enable input, all off leaves the motor enabled and holding. All valves de-energised releases every held part (3/2 NC valve: INFERRED, no datasheet read). Each line therefore needs a target state, and G3 tests against it.

### Owner decisions still outstanding

1. **Hold or drop the vacuum on a stop.** The present policy is that a stop leaves vacuum as it is and a held part stays held (`webui-server.ps1:8444-8445`; this file `:4727`). Whether a software stop should drop a held part has been open since step 20 (`:4739`, item 2). With a PLC on the head the answer is also a property of its output wiring: at a PLC STOP, fault, power loss or loss of Ethernet the vacuum valves either hold or release. **Not decided.** G3 cannot be run before it is.
2. **The stop and E-stop arrangement for the head.** One option exists, and it is not a design: the existing E-stop contact in series with the coil of a contactor that cuts the head driver supply, no PLC output in that path, an auxiliary contact read by a PLC input. A contactor on the valve supply is a separate decision. It would reverse the recorded property that the E-stop leaves pneumatics alone, so every E-stop would drop every held part. Either rewires the machine's only protective device and needs a qualified electrical review and its own entry here first. It would not be a safety function: a contactor can weld unmonitored, and the auxiliary-contact read is software. **Not decided.**
3. **Blocking or queued writes to the PLC** (host design, later stage). A synchronous round trip would use the cycle executor's whole budget (`step_budget_ms` 5.0, `cycle.ps1:1130`). Queued writes make a `$true` mean "queued", not "left this PC", which weakens the `frame_not_sent` fault (`cycle.ps1:1166`). **Not decided.**

### Verdict and the gates

- Bench evaluation of the board alone, nothing connected to the machine, on a separate laptop: **proceed** (price and return terms are unknown; ask the seller first).
- Fitting it to the head (drivers, valves, sensors, machine): **NO-GO** until G0 to G8 pass. Passing them permits supervised first-motion commissioning only. It is not a clearance and not a safety approval. If the seller cannot supply a manual that names the pulse instructions and the header pinout, the PLC is NO-GO for the head.

These gates are the head PLC's, not the numbered gates of `docs/commissioning-gates.md`.
- **G0, before ANY head motor is connected.** (a) What the E-stop removes on the head is measured: driver supply, valve supply, pump, a held part. (b) With everything unpowered, each Z carriage is pushed by hand: does it hold or fall. (c) A reachable independent isolator sits on the head driver supply during commissioning (a bench aid, not a safety function).
- **G1.** The burn cause is found, or every old-chain part in the head path is treated as untrusted and replaced: the old drivers, wiring and supply, and the new SAMSR motors, their cables and connectors. A new controller on the old chain can fail the same way (INFERRED).
- **G2.** The pulse-header voltage and pinout are measured and compatible with the driver's input stage.
- **G3.** A target state per line is defined first (hamed's hold-or-drop decision, and each driver's enable polarity). Then output states are measured at RUN to STOP, power-up, CPU or watchdog fault, and loss of Ethernet.
- **G4.** Concurrent axes with exact pulse counts and independent ramps are proven, at the rates needed now and at the speeds the project wants.
- **G5.** A working Ethernet protocol with at least 3 simultaneous host connections (main, stop door, link worker), plus GX Works2 occupying a slot while commissioning. Two documented clone behaviours fail this: the 2-channel Modbus class and the one-connection-per-port MC class.
- **G6.** The ack, heartbeat and watchdog ladder is proven on the bench, the blocking-or-queued decision is made, and the stop path is shown not to block.
- **G7.** Docs-first entries are written before any hardware change, including a replacement in the burn-cause work, and the stop and E-stop arrangement is decided. **This entry is the docs-first half of G7. The second half, the decision of the stop and E-stop arrangement, is not taken here (outstanding decision 2).**
- **G8.** First-motion conditions: the axis uncoupled or the nozzle clear of board and feeders, low current, slow speed, homing direction and sensor polarity proven on that axis. No controller-enforced travel limit exists (`docs/SAFETY-RESIDUALS.md:318`); the 42 mm Z limit is a host setting (`:1771`).

### What is MEASURED, what is only INFERRED

| Item | Status | What settles it |
|---|---|---|
| Head board died 2026-10-29 after the rotation-motor swap | CONFIRMED (owner's report) | nothing further |
| Cause of the failure | UNKNOWN | G1, measurements by hamed on the old chain |
| PLC bought, decided, not fitted, not powered | CONFIRMED (owner, 2026-11-01) | nothing further |
| Manual, maker, pinout, instruction list, Ethernet protocol, output state at STOP, scan time, retention | UNKNOWN | the seller's manual; bench tests by hamed on the board alone |
| What the E-stop removes on the head; Z holds or falls | UNKNOWN | G0 (a), (b), measured by hamed |
| Output state at STOP, power-up, fault, Ethernet loss | UNKNOWN | G3, measured by hamed after the hold-or-drop decision |
| De-energised valve vents and releases a held part | INFERRED (3/2 NC, no datasheet) | valve datasheet, then a bench test |
| Outputs sink, 24 V at the `0V 24V 24V` terminals, 44 in and 28 out meaning X0..X53 and Y40..Y73 | INFERRED from the photo and the listing | diode and resistor test, continuity, a meter, by hamed |
| Ethernet writes unauthenticated, remote RUN and STOP possible | INFERRED from the candidate protocols | G5, including a test that a remote RUN energises nothing |
| Pulse rate at the host's assumed speeds (Z about 1.0 kpps, R about 5.9 kpps) | INFERRED (arithmetic on assumed speeds) | G4 |
| Pulse rate at the speeds the project wants | UNKNOWN | G4 |
| Z = 100 pulses/mm | MEASURED on the old chain only (1000 steps = 10 mm, 2026-10-18, `:1766`); unmeasured on any PLC chain | G8, a ruler, by hamed |
| R = 6400 steps per 360° (17.778 per degree) | assumed, never measured (`cycle.ps1:1130`; this file `:3568`); the motors were swapped | a 360° test by hamed |

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server). `UnverifiedRotationFeedback` stays active (`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`), and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing; for the head leg that note is rewritten only after a bench proof. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No register item is added or retired by this entry, and none of the new open items below is an enum entry.
- New open items: the head leg of a stop reaches nothing today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded, and Z self-locking is unknown; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are unauthenticated.
- No `⚠` note in the code or the documents is rewritten or softened by this entry. The notes saying the effect of `106r` on a Z lift is unproven stay as written: they hold now because no board receives it, and would hold later because a PLC's answer to a translated stop is unmeasured.

**Not run, not fitted.** No code, test or script was changed by this entry, no packet was sent to any machine address, and no hardware was powered or connected. The PLC is in its box. Nothing was run in GX Works2 and nothing was compiled or run on the PLC. A draft ladder made of standard instructions only, a register contract, a mock PLC, a read-only probe tool and a bench kit were written afterwards under `head-plc/` (same branch, same day); the PLC's motion module is **not written** and is blocked until the seller's manual names its pulse instructions and header pinout. Every physical step is hamed's, at the bench.

## 2026-11-02 (finding, nothing fitted) — a third-party open-source PLC firmware (Chuanrenji FX3U-IE V8.8) was found; the V8.8 image and pin map are REFUTED as this board's firmware, whether the clone derives from that family is UNKNOWN, and the head PLC stays NO-GO until G0 to G8

**Status words used below.** The vocabulary of the 2026-11-01 entry (CONFIRMED, INFERRED, GUESS, UNKNOWN, MEASURED), plus **SOURCE** (a vendor source file and line opened in this session, in a scratch copy that is not part of this repository) and **DOC** (a PDF in the same package, text-extracted). Every statement below about that package is **V8.8 only**: it describes those files and says nothing about the PLC hamed bought until the seller or a bench test says so. **As of this entry nothing about the PLC has been measured by anyone.** Logged before `docs/HARDWARE-FINDINGS.md` §24 and the rows, rules and questions added to `docs/HEAD-PLC.md` (§4.1, §4.3, §8, §9.3), as the standing rule above requires.

**What changed.** One finding. No hardware, no code and no decision. hamed found a third-party zip of firmware for a Chuanrenji "FX3U-IE" controller, version V8.8 (target STM32F103VE, a W5500 Ethernet chip, an FX2N-class ladder interpreter, source and Keil project included). It was read statically from a scratch copy. Nothing was built, flashed, run, sent or fitted, and nothing from the package was copied into this repository (licence status below). The PLC is still in its box.

### Three verdicts

1. **"The V8.8 image and its pin map are for the PLC hamed bought": REFUTED** (SOURCE and DOC, V8.8 only). The project targets an STM32F103VE; it reads inputs X0 to X24 and drives outputs Y0 to Y17 only; its pulse-output code is compiled out and, when compiled in, serves 2 channels, where the listing says 16. The listing's name grammar also differs from the package's own. Flashing that image, or driving the board by its pin map, would be a guess with a machine behind it. **Do not flash it.** Evidence rows: `docs/HARDWARE-FINDINGS.md` §24.2.
2. **"The bought clone derives from the Chuanrenji firmware family": UNKNOWN, leaning no.** The only same-family signals are weak (a MAC prefix, a default IP and a port, all of which sit in W5500 layer code that still carries development-board sample text). Only two signals would be family-specific, the layout of the `D7000` block and a malformed exception length, and both need the board powered and a frame sent, which is the seller's answer or a later decision, not this entry's. No probability is attached.
3. **"The package is a useful read-only reference": yes.** It shows what an FX2N-class clone can do wrong, which sharpens the seller questions (new questions 16 to 26 in `docs/HEAD-PLC.md` §8) and the bench tests. It is not evidence about this board, and its licence is unclear (the mirror's README names none and its `LICENSE` is an unfilled template; not legal advice), so it stays outside the repository and is cited by file and line.

### What this does not change

- **No gate closes.** G0, G1, G2, G7 and G8 are untouched. G3 is **sharpened, not advanced**: V8.8 shows that output pins can sit unconfigured behind a long busy-wait at boot, that outputs can hold across a download and across loss of Ethernet, and that a brown-out routine can clear Y before saving, so each of those is now a named thing to ask the seller about and to measure (HEAD-PLC question 19). G4 gains nothing: V8.8's pulse engine is compiled out and has two channels, which says nothing about sixteen. G5 gains a **testable hypothesis** (V8.8's stack has eight sockets, but its service loop handles one socket per pass), not a result for this board. G6 gains **hazards** listed under the next heading. The 2026-11-01 verdict stands in full: fitting is **NO-GO**; bench evaluation of the board alone, on a separate laptop, nothing connected to the machine, is proceed.
- **A stop still reaches no head device today**, and a stop must still reach three controllers over three links, with `smt-contract`'s arm gate and admission check per command, not per link. Nothing here closes either gap, and nothing here changes what the E-stop removes on the head (unrecorded, G0 (a) and (b)).
- **Unauthenticated Ethernet is no longer only inferred for one design.** V8.8's Modbus TCP server has no authentication, and a write to an unmapped coil returns success (SOURCE, V8.8 only). That is the same exposure the 2026-11-01 entry recorded, now seen in a real implementation of the class. The head network stays isolated permanently.
- **A remote STOP is reachable in V8.8 without any login (V8.8 only).** The coil window from 3840 is the block of special relays that holds the byte the interpreter tests to decide whether to run, so an unauthenticated Modbus write there can soft-STOP the ladder, and the soft-stop path clears Y and wipes the volatile ranges unless a program download is in progress (SOURCE for the coil window, the run-byte test and the soft-stop path: `FX3U-IE-V8.8/users/PLC_CONF.H:626-627`, `FX3U-IE-V8.8/users/ladder.c:6319` and `:6570-6583`; INFERRED for the combined effect, which was not run). This sharpens the 2026-11-01 note that every candidate protocol may allow a remote STOP, and it is one more reason the head network stays isolated and a write to an unidentified PLC is never sent (`docs/HEAD-PLC.md` section 4.3).
- **No safety function is claimed by this entry or by anything it describes.** Nothing in V8.8, in the draft ladder, in the probe tool or in the bench kit is a safety device or a substitute for the E-stop, and a ladder, a watchdog or a refusal inside an uncertified controller stays an interlock that depends on that controller working.

### New open items, all V8.8 only (each is a question for this board, not a finding about it)

- A scan that Modbus service can delay: V8.8 serves Modbus in its main loop between scans, a blocking `send()` sits in that path, and the watchdog (about 3 s in V8.8) is fed only in that loop. The scan delay is SOURCE for the loop and **INFERRED** for the duration. A stop's reach into a PLC of this class would wait on that loop.
- Outputs at boot: V8.8 busy-waits (coded as 2000 ms; the real duration was not measured) before configuring its output pins. What a pin does in that window is **INFERRED** from the STM32 reset state (floating), not from this board. On a sink output into a driver with an enable input, a floating line is not a defined "off" (the 2026-11-01 "Output state at STOP" note, unchanged).
- A brown-out or manual save in V8.8 clears Y, then saves. Retention differs by range: D0 to D199 and D601 to D7999 are wiped at STOP, D200 to D600 survive it, and the `D7000` block is inside the wiped range while also being in the saved range, so a save made while stopped may persist zeros (INFERRED; not traced to the end). A latch or heartbeat kept in the wrong range comes back as zero or not.
- Interpreter behaviour that a ladder cannot see: two transfer flags that nothing clears, a flag that block-clear and some transfers disturb, and an unknown opcode that raises no flag (SOURCE for each; the effect on the draft ladder under `head-plc/` is **INFERRED**, nothing was run, and that ladder is not called broken). Whether this board's interpreter has the same properties is **UNKNOWN**.

### Owner decisions

None taken or implied. Outstanding decisions 1 to 3 of the 2026-11-01 entry stand unchanged. One new choice is **not** made here: reading the board's MCU identification and read-protection state over a debug probe is a separate decision, needs its own docs-first entry before it is done, and is not part of the identification order in `docs/HARDWARE-FINDINGS.md` §24.4.

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server). `UnverifiedRotationFeedback` stays active (`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`), and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing; for the head leg that note is rewritten only after a bench proof. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No register item is added or retired by this entry, and none of the open items below is an enum entry.
- Open items carried unchanged from 2026-11-01: the head leg of a stop reaches nothing today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded, and Z self-locking is unknown; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are unauthenticated. A stop must still reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- Open items added by this entry, all V8.8 only (each is a question for this board, not a finding about it): a scan that Modbus service and a blocking `send()` can delay; outputs unconfigured behind a long busy-wait at boot; a brown-out or manual save that clears Y first and then saves; retention that differs by range and a `D7000` block that sits in both a wiped and a saved range; interpreter flags and an unknown opcode that a ladder cannot see; a remote STOP reachable without a login (see "What this does not change").
- No `⚠` note in the code or the documents is rewritten or softened by this entry, and no gate or NO-GO wording of the 2026-11-01 entry is changed. The notes saying the effect of `106r` on a Z lift is unproven stay as written: they hold now because no board receives it, and would hold later because a PLC's answer to a translated stop is unmeasured.

**Not run, not fitted.** This entry changed no code, test or script, and wrote no `MigrationGap` row. No packet was sent to any machine address, and no hardware was powered or connected. Nothing was run in GX Works2, on Windows, or on the PLC, and the vendor tree was only read. A receive-side tolerance for a 9-byte Modbus exception reply, and a guard so that a normal 8-byte reply with no byte count is classified instead of raising an `IndexError`, both with tests, were written afterwards in `head-plc/tools/plc_probe.py` (same branch, same day); neither adds a frame, a port or a send path. The identification mode `identify --family crj` is not built. Every physical step is still hamed's, at the bench.

## 2026-11-02 (evidence, nothing fitted, later the same day) — the maker's F3U manual, a factory board diagram and seller chat answers arrived for the head PLC; they are DOC and CHAT evidence, not a measurement and not a hardware change; no gate closes and the PLC stays NO-GO until G0 to G8

**Status words used below.** The vocabulary of the 2026-11-01 and 2026-11-02 entries (CONFIRMED, INFERRED, GUESS, UNKNOWN, MEASURED, SOURCE), plus two for what arrived. **DOC** in this entry means a document the owner received for this PLC and states is the maker's and exact for his board: the F3U manual, the factory board diagram and the factory per-channel register table. **CHAT** means a one-line answer from the seller shop in a chat. The earlier entry's DOC (a PDF in the V8.8 firmware package) is still V8.8 only, and is written "DOC (V8.8)" wherever the two could be confused. **Nothing below is MEASURED.** A DOC or CHAT fact is what a document or a seller says, not what this board does, and no gate is passed from one. **As of this entry nothing about the PLC has been measured by anyone.** Logged before `docs/HARDWARE-FINDINGS.md` §25 and the rows, gate notes, rules and questions added to `docs/HEAD-PLC.md` (§1.3, §6.1 rules R6 to R8, §8.1 and §8.2, §10), as the standing rule above requires.

**What changed.** One finding: evidence arrived. No hardware, no code and no decision. On 2026-11-02, from about 05:00 UTC, the owner (hamed) passed on three things, and states that they are from the maker, exact, and confirmed for his board:
1. **The manual.** A 117-page Chinese "F3U series programmable controller instruction and programming manual" (file `f3u2.pdf`; revision record V1.0 2019-11 and V1.1 2020-01, the latter adding Ethernet and CAN; it names no maker, only "our company"). Page numbers below are PDF page indices. It was read page by page from the page images by several readers and every important figure was re-checked by an independent verifier (360 page-cited facts: 222 confirmed, 83 corrected, 55 read clearly but not independently confirmed, none refuted; two further claims could not be checked from the pages and are not used). Some pages carry annotation overlays over the printed text (the model tables on pp.2 to 9 and several headings), which weakens any number taken from them.
2. **Factory images.** The board diagram of `F3U48-32-16H-CANOPEN` (`factory_board_diagram_F3U48-32-16H-CANOPEN.jpg`), the factory's per-channel register table for the pulse outputs Y0 to Y7 (`seller_register_table_8_channels.jpg`), and photos of the connectors, the RUN/STOP switch, the USB-A socket and the 16 four-pin pulse plugs.
3. **Seller chat.** Short answers from the seller shop (Dongguan Zhongye Electronic Industrial Control), between about 05:19 and 05:32 UTC, five screenshots. They answer some of the owner's batch-1 questions and dodge others (`docs/HEAD-PLC.md` §8.1).

**One scope note, recorded once and not argued again.** The board silk reads `F3U48-30-16H-4AD-2DA-2T-USB-Ethernet` (30 general outputs, Y40 to Y75). The diagram is for the sibling `F3U48-32-16H-CANOPEN` (32 outputs). The owner states that both documents apply to his board. The facts below are tagged DOC on that basis and not SEEN, SELLER or MEASURED; the difference is carried in `docs/HARDWARE-FINDINGS.md` §25.1.

The raw files are kept outside this repository (the manual and the factory images are the maker's documents). Nothing from them is copied here beyond short labels: facts are paraphrased with page numbers. The owner's Persian readout is `/mnt/project-files/head-board-burn/factory-docs-readout-fa.md`. This entry is consistent with it, and adds the points listed under "What the documents add" below.

### What these sources say that touches safety

- **Output state at STOP, power-up, program error, watchdog reset, power loss and cable loss: UNKNOWN.** The manual says nothing about it for pulse, direction or general outputs (readers' checks of pp.43 to 71, 113 and 115, and a later search of the manual's partly garbled text layer: no statement for power-up, no "all outputs off" flag, no cable-loss text; `WDT` appears only in the instruction list on p.20). One CHAT line exists (about 05:32 UTC), in reply to a question that asked, for the pulse, direction and general outputs, what each does after power-up, at RUN/STOP switch to STOP, at a stop by communication command, at a program error or watchdog reset, and at power loss: `跟三菱一样` ("same as Mitsubishi"). It does not say what the state is, for which group, or for how long. It is recorded as a **claim in a chat**. The lead reads it as "outputs OFF and pulses stop"; that reading is recorded as a reading. The parts of the question about an "all outputs disabled" flag and about the time between power-up and the first scan got no answer. No gate uses this line. The 2026-11-01 "Output state at STOP" note stands unchanged: on a sink output into a driver that disables on an energised enable input, "OFF" can mean enabled and holding, and de-energised valves release a held part.
- **The manual's stops are motion-instruction stops, not PLC stops.** A contact switched OFF in mid-move gives a decelerated stop and the end flag M8029 does **not** operate (PDF pp.45 to 47, 52, 54, 57, 60); a limit flag in the direction of travel gives a decelerated stop with M8329 set (immediate for PLSV with acceleration and deceleration off, p.60); an edit made in RUN that changes the ON state of a positioning block decelerates the axis to a stop (p.68). Nothing says what a running pulse train does when the PLC itself goes to STOP, loses power or resets. The per-channel "pulse stop command" row of the factory table (`M8349` for Y0) is a label only; no page says how it is used or that it is an external input.
- **A limit flag is a program bit.** The factory table has a forward-limit and a reverse-limit flag per channel (`M8343` and `M8344` for Y0). The manual never says a physical input feeds them (pp.45, 53, 63, 70), so a limit switch stops nothing unless a ladder copies the sensor into the flag (INFERRED from that silence), and the stop is then a deceleration. **That is a limit inside an uncertified device that depends on the ladder, the scan and the pulse engine, not a controller-enforced travel limit. "No controller or drive enforces a travel limit" stands.**
- **Homing and jog hazards the ladder must respect (DOC).** ZRN stops from creep speed **without** deceleration, so inertia shifts the stop point, and a DOG input other than X0, X1, X4 or X5 is handled in the scan, so its stop position depends on the scan time (pp.44, 45 to 47). PLSV: the sign of the frequency must never be changed while pulsing ("may damage the machinery"), and BUSY going OFF does **not** mean the motor has stopped (p.60). A ladder that waits for M8029 never sees a move aborted by its contact going OFF, and on a limit stop the manual names M8329, not M8029 (that M8029 then stays off is INFERRED). Operand changes in mid-move are ignored until the next drive (pp.52, 54, 57); the factory table lists "change target position" and "change pulse frequency" words for use during a run (`D8460.n`, `D8461.n`) but no page says how they work. DVIT, DSZR and EXTR carry further rules (pp.48 to 50, 55 to 58, 61 to 67). For the head this joins the standing residual that a Z height is a belief: a homed or stopped Z is where a count and a scan-dependent sensor say it is.
- **Ethernet and Modbus are open and unauthenticated as documented.** No authentication or write protection is described anywhere (pp.108 to 113, 82 to 83). The Modbus table lists the outputs Y0 to Y377, the special relays M8000 to M8511 and the special registers D8000 to D8511 as readable **and writable** (p.83), and the special registers include the serial-port settings. That table is the serial Modbus table (its header names FX3U/FX3UC); that it holds for Modbus TCP is not stated. At the factory sockets 4 and 5 are **open** with the "programming-port protocol" on TCP ports 5556 and 5551, and sockets 6 and 7 are open as UDP on ports 5558 and 5559 (pp.109, 110). What the programming-port protocol permits over Ethernet (program transfer, remote RUN and STOP, device writes) is **not stated** (UNKNOWN). The factory diagram's feature list also claims support for program download "through any communication port" (支持任意通讯口下载程序), naming no port, tool or protection, so a network program write is a documented possibility and not a ruled-out one (the reading is INFERRED). Modbus TCP exists only as protocol mode 3 in a socket option word, sockets 0 to 3 ship closed, and **its TCP port is not stated**. The IP address is a register pair, `R30100` and `R30101`, writable by the program, and no page says when a new value takes effect or how a board is recovered after a wrong IP or socket word. The default `192.168.0.150/24` lies **inside the ZMC's subnet** (the ZMC is at `192.168.0.11`, the machine PC at `192.168.0.106` on it). **The head network stays isolated permanently**, the board's address and socket words are changed only by the owner at the bench and never by software, and the V8.8 rows of `docs/HARDWARE-FINDINGS.md` §24 (port 5000, 192.168.1.88) are V8.8 only and are superseded for this unit by these defaults, which are themselves DOC and untested.
- **A keyword can lock the board for good.** Once a keyword is set, the only release for the strongest kinds is a full memory clear, and the "super encryption" cannot be cracked (manual p.11; CHAT about 05:27 UTC: no keyword is set at the factory, the programmer sets it, after setting it the PLC memory must be cleared and the program re-written). **Rule: no keyword is ever set on this board** (`docs/HEAD-PLC.md` §6.1 R6). The manual and the diagram each print a fixed super-password string; it is deliberately **not written anywhere in this repository**. Whether a keyword is already set on the unit is not stated and is a bench check; a memory clear may also remove the program and the network settings (not stated).
- **Retention is Flash with unknown write behaviour.** The preface says data and the program are kept in Flash without a battery (p.1). The diagram lists power-off memory as `D200` to `D7999` and says it is software-settable, and lists `R0` to `R32767` as supported; the manual's device tables mark `D200` to `D7999` and `R0` to `R32767` retentive and call `D0` to `D199` and `M0` to `M499` "supports retention", which is ambiguous (pp.12 to 18, which for the 48-point model is an overlay on a copy of the 32-point table). When values are written to Flash, how a power loss is handled and the write endurance are **not stated** (CHAT: "memory chip", which is not an answer). **Design rule: no retentive register is written cyclically until the bench shows which ranges are retentive and how they are written** (`docs/HEAD-PLC.md` §6.1 R7). The draft ladder `head_v0` rewrites its heartbeat and sampled words every scan in ranges that may be retentive (`head-plc/ladder/DEVICES.md`); that is recorded as an open item below and `head_v0` is not changed here.
- **The pulse headers.** Each of the 16 four-pin plugs is labelled `DIR+ DIR- PUL- PUL+` in the maker's driver sketch, and the factory text says, in effect, "high-speed differential port, outputs pulse plus direction, do not connect 24 V" (diagram; photo callout). The physical pin order and orientation on the board, the signal level, the drive current and what the two "+" pins are (a driven complement or a fixed rail) are **not given** (UNKNOWN). The board has **no stepper drivers**: sixteen external drivers with differential pulse and direction inputs are still needed (an owner-side need, not a decision made here).
- **Outputs and inputs.** The general outputs are described as NPN open collector, "24V 3A", drawn with the coils between +24 V and the output and the common terminals C0 and C1 on 0 V (diagram; CHAT: "NPN input output"). Whether 3 A is per point, per group or in total, the flyback and short-circuit protection, and the supply range are **not stated**. The inputs are NPN by CHAT; the sketch's COM wiring is not an answer to which of COM-to-0V or COM-to-24V turns an input on, so no sensor is wired from it (`docs/HARDWARE-FINDINGS.md` §25.9).

### What the documents add (beyond the readout already sent)

- **The per-channel flag and register blocks** for all 16 pulse channels are given only as block bases; the layout inside a block comes from the factory table for Y0 to Y7 only. **The layout for Y10 to Y17 is INFERRED** (same `+n` layout) until a bench check. Where the manual and the factory table disagree the factory table is the basis, with the reasons in `docs/HARDWARE-FINDINGS.md` §25.4. Two collisions were found that the readout did not list. (1) The manual gives `D8410` to `D8419` as COM2 serial-communication registers (pp.104, 107, 108) and the factory table gives the same addresses to the Y4 block. (2) The manual gives `M8438` as the COM2 communication-error latch and `D8438` as its error code (p.86; p.107 pairs `M8063` with `M8438`), and the factory table's Y6 block (`M8430` to `M8439`, `D8430` to `D8439`) puts the positioning-instruction-driving flag at `M8438` and the acceleration-time register at `D8438` (the `+8` offset of the Y0 to Y7 layout, DOC). Both are DOC against DOC with no basis chosen, and what a COM2 error or a ramp write would do to the other's word is INFERRED, not seen. The Y6 busy flag `M8430` (`+0`) is not part of the second collision. Until a bench test, the board's serial RS or RS2 instructions and every COM2 setting are not used.
- **Rates.** CHAT: the first 8 axes 300 kHz, the last 8 axes 200 kHz. The silk says 400K, the diagram 500K, the manual's tables 300K, 500K and 1M, and the frequency operands of ZRN, DRVI, DRVA and DVIT stop at 200,000 Hz (32-bit; 32,767 Hz for 16-bit; pp.43, 51, 55). PLSV accepts a wider range, -999,999 to +999,999 Hz in its 32-bit form (p.58), with 200,000 Hz only as the initial value of its maximum-speed register (p.60); the page does not say how a value above that register is treated. The manual also warns that interpolation above 200K on any axis does not run correctly (pp.61, 63). **Planning ceiling for this repository: 200 kHz per axis.** That ceiling is this repository's own choice, not a limit the board is documented to enforce, and no document makes it protect a driver. Whether 16 axes run together at those rates is UNKNOWN; the CHAT line answered a question that also asked about a total pulse limit and CPU load, and gave no answer to that part.
- **The instruction list** names PLSY, PWM, PLSR, PLSV, DRVI, DRVA, ZRN, DSZR, DVIT, TBL, EXTR 0, 1 and 2, and the Modbus instructions IVRD, IVWR, IVMC and ADPRW (pp.21, 23, 24). The operands of PLSY and PLSR are **not described**: the manual defers to the original FX3U manual (pp.19, 67). The instruction operand tables name Y000 to Y007 as selectable pulse outputs (footnotes on pp.44, 48, 52, 54, 55, 59), while the diagram and the CHAT line give 16 axes up to Y17. That the instructions accept Y10 to Y17 is therefore **not documented** and is the first thing the bench checks.

### What this does not change

- **No gate closes, and none is advanced to "passed" by DOC or CHAT evidence.** Each gate's criterion is a measurement on this board. `docs/HEAD-PLC.md` §1.3 re-reads G0 to G8 one by one. G0 and G1 are untouched (the documents say nothing about the E-stop's reach, a Z carriage falling, or the burn cause). G2 gains a documented claim to confirm (label order, "no 24 V") and loses none of its measurements. G3 gains a chat claim and no number. G4 gains per-channel registers and a rate ceiling to test, not a proof of 16 concurrent axes. G5 gains a documented socket model, not a working connection count. G6 gains named hazards (M8029 on abort, BUSY not meaning stopped, retentive writes). G7's second half (the stop and E-stop arrangement) is still the owner's undecided choice. G8 is unchanged: the limit flags are program bits and the homing instructions have the hazards above.
- **The 2026-11-01 verdict stands in full.** Fitting the PLC to the head is **NO-GO** until G0 to G8 pass, and passing them permits supervised first-motion commissioning only. Bench evaluation of the board alone, nothing connected to the machine, on a separate laptop, is proceed. The condition "a manual that names the pulse instructions **and the header pinout**" is met for the instructions and **not** for the pinout (label order only, no physical pin order or level), so that sentence of the 2026-11-01 entry is not discharged.
- **A stop still reaches no head device today,** and a stop must still reach three controllers over three links, with `smt-contract`'s arm gate and admission check per command, not per link. Nothing here closes either gap, and nothing here changes what the E-stop removes on the head (unrecorded; G0 (a) and (b)).
- **Nothing here claims a safety function.** The RUN/STOP slide switch on the board is not a stop device for the machine: what the lines do when it is moved to STOP is UNKNOWN (CHAT claim only), and the drivers' enable state is not the PLC's. A ladder, a watchdog, a limit-flag copy or a refusal inside this controller remains an interlock in an uncertified device that depends on the ladder, the scan, the pulse engine and the outputs all working.
- **Unauthenticated Ethernet stays the exposure the earlier entries recorded,** now read from the maker's own manual instead of inferred from candidate protocols, with default-open sockets added.

### New open items, all DOC or CHAT (each is a question for this board, not a finding about it)

- The outputs' state at power-up, STOP, program error, watchdog, power loss and cable loss: one chat claim, no manual statement, no number.
- Pulse-header pin order, orientation, level and drive current: not given.
- Whether the instructions accept Y10 to Y17, the register layout of those channels, and whether 16 axes run together at the stated rates: not documented.
- Whether any physical input feeds the limit flags: not stated; assumed not.
- What the default-open programming-port sockets (5556, 5551) and the UDP sockets (5558, 5559) permit: not stated. The Modbus TCP port and how it is enabled: not stated.
- Which ranges are retentive, how and when they are written, and the endurance: not stated. `head_v0` rewrites words every scan (heartbeat, sampled copies, per-axis scratch) that may sit in retentive ranges.
- Watchdog and scan time: not given (CHAT "scan cycle 10 ns" is the manual's basic instruction speed, not a scan time).
- Whether a keyword is already set on the unit, and what a memory clear removes.
- The two collisions between COM2 serial registers and the channel blocks: `D8410` to `D8419` against the Y4 block, and `M8438` and `D8438` against the Y6 block's `+8` words.
- `CLAUDE.md` (the head-controller paragraph added on 2026-11-01) still says "nothing about it is documented: no manual, maker, pulse-header pinout, instruction list, Ethernet protocol or output state at STOP exists for it". That sentence is stale against this entry's DOC and CHAT evidence, and this branch does **not** edit it: `docs/HEAD-PLC.md` 9.2 records that as a later, separate edit for the owner or the lead. Until it is made, a reader of `CLAUDE.md` alone is told the opposite of what these documents record. The safety wording of that paragraph (no safety function, the head leg of every software stop reaches no device, the E-stop effect on the head unrecorded) is unchanged here and still true, and nothing in this entry's evidence changes the NO-GO.

### Owner decisions

None taken or implied. Outstanding decisions 1 to 3 of the 2026-11-01 entry stand unchanged: hold or drop the vacuum on a stop; the stop and E-stop arrangement for the head; blocking or queued writes to the PLC. Two things are needed from the owner's side and are not decisions of this entry: sixteen external stepper drivers with differential pulse and direction inputs (the board has none), and the head facts already listed in `docs/HEAD-PLC.md` §9.3 (old drivers, head 24 V, the E-stop and Z-fall measurements).

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server, and the PLC's limit flags are program bits). `UnverifiedRotationFeedback` stays active (`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`), and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing; for the head leg that note is rewritten only after a bench proof. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No register item is added or retired by this entry, and none of the open items above is an enum entry.
- Open items carried unchanged from 2026-11-01 and the earlier 2026-11-02 entry: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded, and Z self-locking is unknown; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are unauthenticated; the hold-or-drop decision and the stop and E-stop arrangement for the head are open owner decisions. A stop must still reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- Open items added by this entry: see the list above. None retires or softens any earlier item.
- No `⚠` note in the code or the documents is rewritten or softened by this entry, and no gate or NO-GO wording of the 2026-11-01 or earlier 2026-11-02 entry is changed. The notes saying the effect of `106r` on a Z lift is unproven stay as written: they hold now because no board receives it, and would hold later because a PLC's answer to a translated stop is unmeasured.

**Not run, not fitted.** This entry, as first written, changed no code, test, tool, `head-plc/regmap.json` or layout id (0x0195, 405), and wrote no `MigrationGap` row. No packet was sent to any machine address, and no hardware was powered, connected or measured. Nothing was run in GX Works2 or on the PLC. The PLC is in its box. Every physical step is still hamed's, at the bench.

**Written afterwards (same branch, same day), in this order.** (1) `docs/HARDWARE-FINDINGS.md` section 25 and `docs/HEAD-PLC.md` (1.3, 6.1, 8, 10), already named above. (2) `head-plc/ladder/axis_pins.json` was **partly filled** from the DOC evidence: the pulse output, the direction output and the busy flag of all 16 axes (the pairing and the Y0 to Y7 busy flags are DOC; the `+0` position of the busy flag of Y10 to Y17 is INFERRED, only its block address is DOC; which header carries which axis is a PROPOSAL). `family`, `start_timeout_ms`, `ramp_reg_unit`, every `dir_positive_on` and every `ramp_reg` stay **null** on purpose (they are bench facts no document gives), so `gen_axis_blocks.py` still **refuses to emit with exit 2** (18 values listed: the family, the start timeout and the 16 `dir_positive_on`) and module A still answers RANGE to every move. (3) `head-plc/ladder/test_gen_axis_blocks.py` was changed with it: one test about the old all-null table was renamed and rewritten, and a new class (`TestShippedPinTable`) pins the filled part to the factory channel table, checks that no tag in the file is MEASURED, and checks that the shipped table still refuses with exactly the 18 bench facts (**corrected in the 2026-11-02 (review) entry below**: the refusal lists 18 of the table's 35 null bench facts). (4) `head-plc/bench/BENCH-FA.md` and `head-plc/bench/RESULTS-FA.md` gained the Persian cards **T15 to T17** (channel blocks, instruction acceptance with direction pairing and limit flags, write-once retention) and their result rows, the expected values of T0 to T14 were updated with the DOC and CHAT facts, and the retention steps of T2 moved to T17. Nothing in (2) to (4) is MEASURED, none of it passes a gate, `head-plc/regmap.json`, the layout id 0x0195 (405), the host link and `head_v0.il.txt` are unchanged, no packet was sent to any machine address, and nothing was run in GX Works2 or on the PLC. A review round the same day then corrected this entry (the second COM2 collision, the PLSV frequency range and the stale `CLAUDE.md` sentence, all above) and moved a retention test cell out of the network-word range (`R30100` to `R30156`).

## 2026-11-02 (evidence, nothing fitted, later again) — an unattributed text arrived in reply to the header, output-state and Modbus questions; it is recorded as UNATTRIBUTED, neither CHAT nor DOC, and it closes nothing

**Status word added: UNATTRIBUTED.** The vocabulary of the earlier 2026-11-02 entries (CONFIRMED, INFERRED, GUESS, UNKNOWN, MEASURED, SOURCE, DOC, CHAT) is unchanged. **UNATTRIBUTED** means a text the owner pasted into the thread without saying who wrote it. Here: at about 10:18 UTC the owner pasted a long Persian text, with the Chinese words 关闭, 保持 and 悬空 left in, apparently in reply to the three priority questions of `/mnt/project-files/head-board-burn/manufacturer-questions-batch2-zh-fa.md` (header pin order and level, output states, Modbus TCP). **It is not CHAT**, which in this register is a one-line answer in the seller shop's chat, because nothing says it came from the seller; if the owner says it did, it becomes CHAT and the differences listed below still stand. **It is not DOC.** Its wording is generic ("usually", "the common standard", "look at the silkscreen printed on the board", an analogy to a driver chip, "usually applied fully and stably after a power cycle or a hardware reset"), and it cites the manual's own section 8.2 and pages 110 and 111 for the Ethernet registers (in this PDF there are two sections numbered 8.2; the option-word table is on p.109, and pp.110 and 111 hold the socket instructions, so the citation does not land on the table it describes), so it adds nothing a reader of the manual and of general PLC practice could not write. It may have been written by a person or by a tool; the text does not say. **Nothing in it is MEASURED**, and **no gate is passed from it.** Logged before `docs/HARDWARE-FINDINGS.md` §25.14 and the notes added to `docs/HEAD-PLC.md` (§8.3, the legend, §3.6, the G3 row of §1.3, the valve row of §2, §10.4) and to the Persian bench cards, as the standing rule above requires.

**What changed.** One finding: a text arrived. No hardware, no code and no decision.

### What the text says, and how each part compares with the documents

- **Pulse and direction outputs: type, level, current.** It says: a 5 V differential line driver "like an AM26C31", high about 3.5 to 5 V, low about 0 to 0.5 V, up to about 20 mA per pin. The maker's documents say "high-speed differential port, outputs pulse plus direction, do not connect 24 V" and give no voltage, current or chip (`docs/HARDWARE-FINDINGS.md` §25.9). The 5 V, the levels, the current and the chip name are therefore **not in any document of this board**; they are the figures of a driver-chip class. UNATTRIBUTED, not used for any decision. The drivers' input limits against a measured `PUL+` voltage stay bench item T4.
- **Pin order.** It says: pin 1 `PUL+`, pin 2 `PUL-`, pin 3 `DIR+`, pin 4 `DIR-`, "the common standard", and adds that the silkscreen must be checked so that nothing is connected the wrong way round. The maker's sketch draws the four positions as `+ Y(dir) Y(pulse) +` with the label order `DIR+ DIR- PUL- PUL+`, so both outer pins are `+`. Read from one end the sketch gives `DIR+ DIR- PUL- PUL+`, from the other `PUL+ PUL- DIR- DIR+`. **The text's order matches neither** (it puts `DIR-` on an outer pin and `DIR+` on an inner one; it equals the second reading on the pulse pair, pins 1 and 2, with the direction pair exchanged). It gives no notch orientation and no rule for numbering the pins. **The pin order stays UNKNOWN, and no wire is connected on the strength of this text.** A wrong guess puts a pulse onto a direction input or a direction onto a pulse input once a driver is attached.
- **Output states.** For pulse `Y0` to `Y17`, direction `Y20` to `Y37` and general `Y40` and up, it says: before the first scan, all OFF (no duration); RUN/STOP switch to STOP, pulses OFF at once, direction "hold or OFF", general "hold"; stop by a communication command, all "hold"; program error or watchdog reset, all OFF; power loss, "floating or OFF"; cable removed, all "hold" (unless a network monitoring timer is defined). It also says that a running pulse train stops at once when the PLC goes to STOP. The manual is silent on every one of these (see the earlier entry above). The text does not say what a stop by communication command stops. **If** that command leaves the PLC in STOP, its answer (all "hold") conflicts with the switch-to-STOP answer (pulses OFF, general "hold"); the question asked the two as separate events. "Hold or OFF" and "floating or OFF" are not answers. **The output state stays UNKNOWN.** Three consequences are recorded, none of them a conclusion:
  1. The lead's earlier reading of the chat line "same as Mitsubishi" as "outputs OFF and pulses stop" is **withdrawn as a working expectation**: it never rested on a stated value, and a second, unsourced text now says the opposite for `Y40` and up (the general outputs hold at STOP). Neither is used for any decision. The bench card T3 now carries both claims as values to confirm or refute.
  2. If the general outputs hold at STOP, a stopped PLC leaves the vacuum valves, and any output wired as a driver enable, as they were. A held vacuum valve matches what the repository's stop policy does today, which is itself an open owner decision (hold or drop). What would be **not a safe state** is a held output wired as a driver enable: it keeps a driver energised with no pulses.
  3. If a pulled cable leaves everything held, no PLC reaction to losing the host is documented: `R30107` (communication timeout, 2000 ms) and `R30108` (retries) are listed, but what they govern is not stated. A heartbeat or acknowledgement timeout in the ladder would react, and no such ladder has run on any PLC (G6).
- **Modbus TCP.** It says: port 502 ("the standard port"), station number "usually 1", `H0003` in `R30115` "according to the manual's table if the protocol is enabled through the bits", effect "usually applied fully and stably after a power cycle or a hardware reset". The manual's `R30115` table (DOC, p.109) gives bit 15 = 0 for open, bits 14 to 8 for the socket type (0 TCP server) and bits 7 to 0 for the protocol mode (3 Modbus TCP slave): **`H0003` is that table's composition, INFERRED by this repository from the DOC bit layout (as in `docs/HARDWARE-FINDINGS.md` §25.8), not a statement by the text or by anyone about this board's behaviour.** The manual puts socket 0's local port in `R30123` (p.109) with default 0, so the TCP port is whatever is written there; "502" is a convention, not a documented default. The slave station number of the board's Modbus TCP server is in no register table the manual gives (the stations in the Modbus instructions' operands are the board acting as master, and `D8150` is the CAN station number, not a Modbus one). When a changed socket word takes effect is not stated. **All four stay UNKNOWN as facts about this board.**

### What this does not change

- **No gate closes.** G2 gains nothing: the text's pin order conflicts with the sketch, so it is not even a documented claim to confirm. G3 gains a second unsourced claim and no number. G5 gains no Modbus port. G0, G1, G4, G6, G7 and G8 are untouched.
- **The 2026-11-01 verdict stands in full.** Fitting the PLC to the head is **NO-GO** until G0 to G8 pass; bench evaluation of the board alone, nothing connected to the machine, on a separate laptop, is proceed. The condition "a manual that names the pulse instructions and the header pinout" is still not discharged for the pinout.
- **A stop still reaches no head device today,** a stop must still reach three controllers over three links, and the arm gate and admission check stay per command, not per link.
- **Nothing here claims a safety function.** Nothing in the text is a protection: a "hold" at STOP is a state to be measured, and the network and the Ethernet registers stay unauthenticated as documented.

### New open items

- Who wrote the text: the owner is to be asked; the label becomes CHAT only on his word.
- The pin-order question needs a photograph or drawing of the plug with its notch, not a sentence. The output-state question needs the owner's choice of target first (hold or drop) and then a bench measurement (T3).
- The slave station number, the Modbus TCP port and the moment a socket word takes effect: still unknown; the first read-only contact (`docs/HEAD-PLC.md` §10.3) may show an open port, and only the owner writes network words (rule R8).

### Owner decisions

None taken or implied. Outstanding decisions 1 to 3 of the 2026-11-01 entry stand unchanged: hold or drop the vacuum on a stop; the stop and E-stop arrangement for the head; blocking or queued writes to the PLC.

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server, and the PLC's limit flags are program bits). `UnverifiedRotationFeedback` stays active (`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`), and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing; for the head leg that note is rewritten only after a bench proof. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- Open items carried unchanged: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are unauthenticated; the hold-or-drop decision and the stop and E-stop arrangement for the head are open owner decisions; a stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note in the code or the documents is rewritten or softened by this entry, and no gate or NO-GO wording of an earlier entry is changed. The notes saying the effect of `106r` on a Z lift is unproven stay as written: they hold now because no board receives it, and would hold later because a PLC's answer to a translated stop is unmeasured.

**Not run, not fitted.** This entry changes no code, test, tool, `head-plc/regmap.json` or layout id (0x0195, 405), and `head-plc/ladder/axis_pins.json` is unchanged. No packet was sent to any machine address, and no hardware was powered, connected or measured. Nothing was run in GX Works2 or on the PLC. The PLC is in its box.

**Written with this entry (same branch, same day), in this order.** `docs/HARDWARE-FINDINGS.md` §25.14 (and a pointer in §25.11 item 2 and the §25 intro); `docs/HEAD-PLC.md` §8.3, the legend, notes in §1.3 (G3), §2 (valves), §3.6 and §10.4, and the heading of §8; pointers in `head-plc/README.md`, `head-plc/INTERFACE.md` and `head-plc/ladder/DEVICES.md`; the Persian bench cards in `head-plc/bench/BENCH-FA.md` (summary rows, T3 and T4 step 0) and the rows S-27, S-32, S-36, T3-08 and T3-20 and the rule paragraph of the T3G table in `head-plc/bench/RESULTS-FA.md`. Nothing in them is MEASURED and none passes a gate.

## 2026-11-02 (software, nothing fitted, later still) — on the owner's instruction a best-estimate bench build of the whole head PLC program was written; the canonical pin table still refuses, nothing in the build is MEASURED, and fitting stays NO-GO

**The instruction.** At 10:51 UTC the owner wrote «داداش دیگه یه جوری اوکیش کن تست میگیریم ببینیم کدوما چطوری حل میشه» ("just get it to OK somehow; we will test and see which ones resolve, and how"), and at 10:55 UTC «داداش تو همه رو بنویس لطفا بر اساس چیزی که فکر میکنی به واقعیت نزدیکه» ("please write all of it, based on what you think is closest to reality"). **Reading taken:** write the complete head PLC program, with the closest estimate in place of every value the documents do not give, as a build to load and test on the bench. It is **not** read as a decision to fit the PLC to the head, as a change to any gate, or as a decision on any of the open owner items below; nothing in the instruction says so, and fitting was never the question. Logged before `docs/HARDWARE-FINDINGS.md` §25.15, `docs/HEAD-PLC.md` §11, `head-plc/INTERFACE.md` §7.2 and the code, as the standing rule above requires.

**What changed.** Software only. No hardware, no gate, no owner decision.

### What was written

- **A separate best-estimate file, `head-plc/ladder/axis_pins.guess.json`.** It is not `axis_pins.json` and is never merged into it. Every value carries a label (DOC, INFERRED or GUESS; MEASURED and CONFIRMED are refused by the generator), a reason, and the bench test that replaces it (`settled_by`).
- **`gen_axis_blocks.py --guess`.** It fills **only** the fields `axis_pins.json` leaves null; a value already in `axis_pins.json` always wins. Every filled field is listed in a banner at the top of the output file and again at the top of module B; an output that carries a guess must have `.guess.` in its file name or nothing is written. Without `--guess` the generator still refuses `axis_pins.json` exactly as before ~~(18 nulls: the family, the start timeout and the 16 direction polarities)~~ (**corrected in the 2026-11-02 (review) entry below**: the refusal lists 18 values, the family, the start timeout and the 16 direction polarities, while the table holds 35 null bench facts).
- **A millisecond ramp path in the generator** (option A of `head-plc/INTERFACE.md` §7.1, written up as §7.2). Per move: `t = ceil(1000 x SPEED / ACCEL)` ms into **both** ramp words of the channel block, `SPEED` into the block's maximum-speed register and 0 into its base speed. Setting the maximum speed to the move's own speed makes the two readings of what the ramp time spans (base to maximum, or base to the move's speed) give the same ramp, so that open question no longer changes the result; writing the same time to both words makes the manual's swapped order irrelevant. Rounding up means the realised acceleration is never above the request.
- **The build itself: `head-plc/ladder/head_v0.guess.il.txt`** (module A unchanged except the four `;@CAP_*` lines, plus module B, about 11,600 program steps by the FX step formula, INFERRED) and its drawing `head_v0.guess.ladder.txt`. Both are generated and reproducible; a test fails if either differs from what the generator and the checker make from the committed inputs.

### The estimates (every one is replaced by its bench test; none is MEASURED)

| Item | Value | Label | Replaced by |
|---|---|---|---|
| Pulse instruction family | `DRVI` (`DDRVI`) | GUESS (documented with operands; PLSY's are not and PLSY has no ramp) | T5, T16 |
| Start timeout (request to busy flag) | 200 ms | GUESS | T2, T18-08, T5 |
| Ramp unit | ms | DOC (factory table) | T15 |
| Ramp time range | 50 to 5,000 ms | GUESS (the original FX3U range; the maker prints none) | T15 |
| DRVI speed operand | 10 to 200,000 Hz | DOC | T5 |
| DRVI count operand | ±999,999, 0 excluded | DOC (**corrected in the 2026-11-02 (review) entry below**: no section of `docs/HARDWARE-FINDINGS.md` §25 records this range; its only citation is the manual's pp.51 to 54 in `axis_pins.guess.json`) | T5 |
| Ramp enable flag | `M8338` held ON every scan, one flag for all channels | DOC meaning, GUESS that DRVI needs it | T15 |
| Abort | drive contact OFF plus the block's `+9` "pulse stop command" flag | DOC label (no description), GUESS that it stops at once | T15 step 3, T8 (T8-09, T8-11), T15-16, T15-17 |
| Direction polarity, 16 axes | ON = positive (DDRVI's own convention) | INFERRED | T16-13, then commissioning with the drivers |
| D block of each axis, and its `+8` word | same digits as the busy flag (`D8340` ... `D8290`), `+8` = acceleration time | DOC (Y10 to Y17 layout INFERRED) | T15 |
| The four ceilings `CAP_Z/R_MAX_SPEED`, `CAP_Z/R_MAX_ACCEL` | 200,000 pulses/s and 4,000,000 pulses/s² | GUESS (pulse-engine ceilings, not mechanical limits) | T5 to T7 |

### What this changes in safety terms (none of it is a safety function)

1. **ARM becomes possible with this build.** The ARM gate is unchanged in the code; it refuses while a ceiling is 0, and this build's ceilings are guesses, not zeros. Once armed, `VALVE_SET` can switch `Y40` to `Y47` and a move can pulse any of the 16 channels. On the bench with nothing connected that drives test loads only. **The guessed ceilings are pulse-engine numbers, not what Z or R can survive:** the host's `CFG_*` ceilings at ARM must come from the mechanics (about 1.0 kpps for Z and 5.9 kpps for R, assumed in `docs/HEAD-PLC.md` §2.1), never from these. The canonical `head_v0.il.txt` keeps its ceilings at 0, so ARM stays refused there.
2. **A move the build cannot realise is refused at the device as a PULSE_ENGINE fault**, which latches a stop, not as a RANGE rejection at the mailbox. Module A is unchanged, and a per-move RANGE needs either a module A change or a host-side rule. Under the guessed range a host must keep `SPEED x 1000 / 5000 <= ACCEL <= SPEED x 1000 / 50` and `|DELTA| <= 999,999`. A reason code per axis (`D1100+a`: 1 range, 2 read-back, 3 start timeout) says which, for the GX Works2 monitor (reason 4 is added in the 2026-11-02 (review) entry below).
3. **The abort sets the `+9` pulse stop command** of the channel (a GUESS from the original FX3U). Without it, an abort is a decelerated stop (DOC), and with the guessed range a deceleration can last up to 5 s after the stop. If the guess is wrong and the flag means something else on this clone, an abort could do something else: bench T8 runs before anything is wired. After an abrupt stop of an open-loop stepper the position is unknown; the contract already clears `COUNT_VALID` on an abort.
4. **Module B writes channel registers on every move,** including words the manual also gives to COM2: in the Y4 block `D8412` to `D8414`, `D8418` and `D8419`, and in the Y6 block `D8438` (the manual's COM2 error code) and `D8439`. DOC against DOC, no basis chosen (`docs/HARDWARE-FINDINGS.md` §25.4). The build reads back every word it wrote and refuses the move if one did not take its value; **it cannot detect a word that took the value but is not the one the pulse engine uses.** No COM2 setting and no RS or RS2 instruction is used. (These writes conflict with rule R8; moves on axes 4 and 6 are refused by the bench driver from the 2026-11-02 (review) entry below.) (**Corrected in the 2026-11-02 (review) entry below:** the manual gives `D8412` to `D8414` and `D8438` to COM2, lists `D8419` with its scope unstated, and names neither `D8418` nor `D8439`.)
5. **`M8338` is held ON every scan.** It is one flag for all channels; OFF means a frequency change with no ramp (DOC, PLSV). Holding it ON is the safe direction for an open-loop stepper if DRVI obeys it, and harmless if DRVI ignores it.
6. **Direction.** ON = positive is DDRVI's own convention. Which physical way a nozzle moves for "positive" depends on the driver wiring and is set at commissioning, never from this build. At the contract, Z "up" is a positive delta.
7. **Nothing in the build reaches a head device today.** It is a file. Writing it moved, powered or sent nothing.

### What this does not change

- **No gate closes.** G0 to G8 stay NOT PASSED. Fitting the PLC to the head stays **NO-GO** until they pass; bench evaluation of the board alone, nothing connected to the machine, on a separate laptop, stays "proceed". A guessed value never passes a gate, and the build carries its guesses in its file name and in two banners so that it cannot be mistaken for a measured program (**corrected in the 2026-11-02 (review) entry below**: that held for the IL; the drawing `head_v0.guess.ladder.txt` carried no banner until that entry).
- `head-plc/ladder/axis_pins.json` keeps every bench fact null (its text notes now point at the guess file and the ms path; no value changed). `head-plc/ladder/head_v0.il.txt`, `head-plc/regmap.json` and the layout id (0x0195, 405) are unchanged. The host code (`plc_link.py`, `mock_plc.py`) is unchanged and has no rule for the ms range yet.
- **A stop still reaches no head device today,** a stop must still reach three controllers over three links, and the arm gate and admission check stay per command, not per link.

### Owner decisions

None taken or implied. Outstanding decisions 1 to 3 of the 2026-11-01 entry stand: hold or drop the vacuum on a stop; the stop and E-stop arrangement for the head; blocking or queued writes to the PLC. Whether the ms ramp path, or any value of the guess file, becomes the production table is a decision for after the bench.

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server, and the PLC's limit flags are program bits that this build does not drive). `UnverifiedRotationFeedback` stays active (`rotation_feedback_confirmed` is false, `smt-contract/src/safety_state.rs:315-316`), and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing; for the head leg that note is rewritten only after a bench proof. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- Open items carried unchanged: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are unauthenticated; the hold-or-drop decision and the stop and E-stop arrangement for the head are open owner decisions; a stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note in the code or the documents is rewritten or softened by this entry, and no gate or NO-GO wording of an earlier entry is changed. The notes saying the effect of `106r` on a Z lift is unproven stay as written: they hold now because no board receives it, and would hold later because a PLC's answer to a translated stop is unmeasured.
  (Marked 2026-11-02, review: in that round one `⚠` line of `head-plc/INTERFACE.md` §11 was extended. It has since been restored word for word, and the added clause now stands on its own line below it. See item 2 of the 2026-11-02 (review) entry below.)

**Not run, not fitted.** The build ran only on `check_il_parity.py`'s Python model with a Python stand-in for the pulse engine, written by the same author. It was not compiled in GX Works2 and not run on the PLC or on any PLC. No packet was sent to any machine address, and no hardware was powered, connected or measured. The PLC is in its box.

**Written with this entry (same branch, same day), in this order.** `docs/HARDWARE-FINDINGS.md` §25.15; `docs/HEAD-PLC.md` §11 and pointers in its header and §10.4; `head-plc/INTERFACE.md` §7.2 and the §9 and §12 rows; `head-plc/README.md`, `head-plc/ladder/LADDER-README.md` (§1, §4, §6, §7, §9) and `head-plc/ladder/DEVICES.md` (§3, §8.1); the Persian bench cards in `head-plc/bench/BENCH-FA.md` (a new card T18 for the build, and a T3 step for a stop by communication command) with their rows in `head-plc/bench/RESULTS-FA.md`; then the code: `gen_axis_blocks.py`, `check_il_parity.py` (a narrow, explicit relaxation of its special-device rule for module B only, and `--draw --source`), `axis_pins.guess.json`, the two build files, the text notes of `axis_pins.json`, and the tests. Nothing in them is MEASURED and none passes a gate. (**This list is incomplete; it is completed in the 2026-11-02 (review) entry below.**)

## 2026-11-02 (software, nothing fitted, later again) — a bench driver that can write to the head PLC was written for card T18; it refuses this machine's addresses, it adds no safety function, and fitting stays NO-GO

**The instruction.** At 11:45 UTC this project offered to write the laptop program the best-estimate build needs for its motion steps (card T18 step 5 had no steps because nothing could send a heartbeat, ARM and a move). At 11:56 UTC the owner wrote «بنویس کامل / میخوام در نهایت هماهنگی با کنترلر حرکتی zmc باشه» ("write it completely; in the end I want it coordinated with the ZMC motion controller"), and at 11:58 UTC «اره دیگه چون الان ما کنترل حرکت گانتری و هد روی Zmc303X هستش / و حرکت نازل ها پایین و بالا و چرخش و کل کنترل نازل ها با این برد جدید» ("yes, because the gantry and head motion control is now on the ZMC303X, and the nozzles' up and down movement, rotation and all nozzle control go to this new board"). **Reading taken:** write the bench driver now, then the host integration and the coordination with the ZMC as a separate step with its own entry here before its code. The 11:58 text is read as a description of the target split (gantry on the ZMC, every nozzle function on the PLC, the server coordinating both), **not** as a decision to fit the PLC to the head, as a change to any gate, or as an answer to an open owner item. Logged before `docs/HEAD-PLC.md`, the bench cards and the code, as the standing rule above requires.

**What changed.** Software only. No hardware, no gate, no owner decision.

### What was written

- **`head-plc/tools/plc_bench.py`**, a laptop program for the bench PLC, built on the reference link `head-plc/host/plc_link.py`. Unlike `plc_probe.py`, which is read-only by construction, **this program writes**: the heartbeat, the ARM config, mailbox commands (ARM, DISARM, CLEAR_FAULT, SET_COUNT, MOVE_REL, MOVE_ABS, VALVE_SET, STOP_ALL) and the dedicated stop word. It has three modes: `status` (one read through the main connection only, nothing written), `session` (an interactive prompt with the heartbeat, the stop door and the main link all open) and `t18` (the guided motion steps of card T18).
- **Guards in the program (each one is code in an uncertified laptop program, not a safety function):**
  1. The target must be a literal private, loopback or link-local IPv4 address and is never one of this machine's recorded addresses. The list is imported from `plc_probe.py` (one list, no copy), with no override flag.
  2. The program does nothing without `--confirm-bench-only`, which the operator gives only when nothing of the machine is connected to the PLC: no driver, motor, valve, sensor or machine network, and the laptop is not the machine PC.
  3. The Modbus port has no default: the maker's documents do not state it (`docs/HARDWARE-FINDINGS.md` §25.8), so the operator types the number the bench found.
  4. Every move is checked against the window of the best-estimate build before it is sent (`head-plc/INTERFACE.md` §7.2: speed, count and ramp time). The window is read from `ladder/axis_pins.json` with the gaps filled from `ladder/axis_pins.guess.json`, through the generator's own function, so the program and the build cannot disagree. A move outside the window is refused in the laptop unless that one command carries `--outside-window`, which exists for the one T18 step that must show the build refusing such a move with a PULSE_ENGINE fault.
  5. CLEAR_FAULT asks the operator to type the STOP_EPOCH the program has just shown (rule H11 of `head-plc/INTERFACE.md` §4.8), so a stop is cleared only by a person who saw it.
  6. Ctrl+C at any moment sends the stop through the door's own connection before anything else. Leaving the program switches every valve output off (a command the contract accepts in every state), sends the stop, and closes; the PLC's watchdog then trips on its own because the heartbeat ends.
  7. Every command and every answer is written to a JSON log line **before** the next action, so a crash leaves the record of what was sent.
  8. The ARM config ceilings default to the speeds this project assumes for the mechanics (`docs/HEAD-PLC.md` §2.1: about 1.0 kpps for Z and 5.9 kpps for R, GUESS), not to the build's pulse-engine ceilings. The valve policy has no default: the operator chooses hold or drop for the bench run, and that choice is **not** the owner's hold-or-drop decision for the head.
- **`head-plc/host/mock_plc.py`** gains an optional model of the best-estimate build's motion body (`body="guess_ms"`): a move the mailbox accepts but the window refuses ends as a PULSE_ENGINE fault with the reason kept, as §7.2 describes. It is a model written by the same author as the build. It proves the bench driver reads the build's behaviour as §7.2 states it, never that the board behaves so.

### What this changes in safety terms (none of it is a safety function)

1. **For the first time this project ships a program that commands pulses and switches outputs on the PLC.** It is written for the bench as card T18 describes it: LEDs on `Y40` to `Y47`, a scope on the axis 0 header, nothing of the machine connected. Run against a PLC that is wired to drivers or valves, it moves them. The address guard stops a mistyped machine address; it cannot know what is wired to the PLC it reaches. That is why `--confirm-bench-only` exists, and why the card names what must be disconnected.
2. **A stop sent through this program is a software stop to one device**, over a network and a scan. It reaches neither the ZMC nor the gantry board. The E-stop remains the only stop known to cut power.
3. **A count the program prints is a commanded count**, as the PLC reports it. Whether the pulses left the header is what the scope says, not what the program says.
4. **The window check in the laptop is a convenience, not a protection.** The device's own refusal (the PULSE_ENGINE fault of §7.2) is still the bench's object of study, and the canonical ladder has no window at all.

### What this does not change

- **No gate closes.** G0 to G8 stay NOT PASSED; fitting the PLC to the head stays **NO-GO**; bench evaluation of the board alone, nothing of the machine connected, on a separate laptop, stays "proceed".
- `regmap.json`, the layout id (0x0195, 405), `plc_link.py`, both ladders and both pin tables are unchanged. `webui-server.ps1` and `cycle.ps1` are untouched by this step.
- **Two owner decisions stay open:** hold or drop the vacuum on a stop, and the stop and E-stop arrangement for the head. The third, blocking or queued writes to the PLC, was put to the owner at about 12:05 UTC and **decided at 12:10 UTC (queued)**; it is recorded in the next entry, and this program is unaffected by it (it waits for each answer, as a bench tool should).

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit. `UnverifiedRotationFeedback` stays active. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- Open items carried unchanged: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention; its Ethernet writes are unauthenticated, and this program is one more writer; a stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note in the code or the documents is rewritten or softened by this entry.

**Not run, not fitted.** The program ran only against `mock_plc.py`, in process and on loopback, in its tests. No packet was sent to any PLC or any machine address, and no hardware was powered, connected or measured. The PLC is in its box.

**Written with this entry (same branch, same day), in this order.** `docs/HEAD-PLC.md` §11.5 and the 11.3 bullet on motion; `head-plc/README.md` and `head-plc/tools/PROBE-README.md` (a pointer); `head-plc/INTERFACE.md` §12 (the millisecond-window row); card T18 step 5 in `head-plc/bench/BENCH-FA.md` with its rows in `head-plc/bench/RESULTS-FA.md`; then the code: `head-plc/tools/plc_bench.py`, its tests `head-plc/tools/test_plc_bench.py`, and the `guess_ms` body of `head-plc/host/mock_plc.py` with its tests.

## 2026-11-02 (owner's decision, nothing fitted) — writes to the head PLC go through a queue and a link worker, and the stop goes through its own pre-opened connection; gate G6 stays NOT PASSED

**The decision.** At about 12:05 UTC this project put to the owner, on a decision card in the thread, the question that `docs/HEAD-PLC.md` §4.5 and gate G6 had left as "DECISION REQUIRED, NOT MADE": should commands to the head PLC wait for the PLC's answer, or go through a queue with a separate sender? Option A read «فرمان‌ها از صف می‌روند و جوابشان جدا می‌آید. توقف از اتصال جدا می‌رود و PLC خراب توقف ZMC را عقب نمی‌اندازد.» ("commands go through a queue and their answers come back separately; the stop goes over a separate connection, so a broken PLC does not delay the ZMC stop"), recommended; option B read «ساده‌تر است، ولی PLC کند یا قطع چرخه را نگه می‌دارد و توقف گانتری را عقب می‌اندازد.» ("simpler, but a slow or disconnected PLC holds the cycle and delays the gantry stop"). **At 12:10:25 UTC the owner chose option A.** Logged here before `docs/HEAD-PLC.md` §4.5, gate G6's row and `head-plc/INTERFACE.md` §12, as the standing rule above requires.

**What it decides.** Software architecture of the future host integration only:

- every head command from `webui-server.ps1` and `cycle.ps1` goes into a queue that a link worker sends to the PLC; the caller is never held for the PLC's round trip, so the cycle executor's step budget and the stop core's ordering are not exposed to a slow, dead or half-open PLC;
- a queued command's result is therefore "queued", not "sent" and not "done". What the PLC said (ACCEPTED, REJECTED, UNCONFIRMED) arrives later as a separate result, and the server's faults and interlocks must be written against that result, never against the queueing call returning;
- the stop never enters the queue. It goes over its own pre-opened connection with hard short timeouts (rule H12 of `head-plc/INTERFACE.md` §4.8), a command issued before a stop is never written after it (H15), and an unconfirmed command is never re-driven after a stop or past a bounded age (H14).

**What it does not decide or change.**

- **Gate G6 stays NOT PASSED.** G6 also needs the acknowledgement, heartbeat and watchdog ladder proven on the bench and the stop path shown not to block (bench T13, which can only run after a host integration exists). Only G6's "decided" clause is met.
- No gate closes, and fitting the PLC to the head stays **NO-GO** until G0 to G8 pass. Nothing is written into `webui-server.ps1` or `cycle.ps1` by this entry.
- The other owner decisions stay open: hold or drop the vacuum on a stop, and the stop and E-stop arrangement for the head.
- A queue adds no safety function. It moves the risk: a command can now be accepted by the queue and refused, or never answered, by the PLC, and the operator must see that difference.

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit. `UnverifiedRotationFeedback` stays active. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- Open items carried unchanged: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated; a stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note is rewritten or softened by this entry.

**Written with this entry (same branch, same day).** `docs/HEAD-PLC.md` §4.5 status, the G6 rows of §1.3, the decision notes of §9.2, §9.3 and §11.3; `head-plc/INTERFACE.md` §12.

## 2026-11-02 (review, software only, nothing fitted) — corrections to the best-estimate build entries; reason 4 added; Y4 and Y6 moves refused by the bench driver

**What started it.** A review of the commits written with the two best-estimate entries above (the one marked "later still", which wrote the build, and the one marked "later again", which wrote the bench driver) set what those entries and the documents say against the code, the pin tables and the build. It found statements that do not match the repository, one defect in the generated module B, and one conflict between the build and bench rule R8. Every change below is a correction or a refusal; none adds a capability. Logged before the corrections in `docs/HARDWARE-FINDINGS.md` §25.15, `docs/HEAD-PLC.md`, `head-plc/INTERFACE.md`, the ladder documents, the bench cards and the code, as the standing rule above requires. Each wrong statement in an earlier entry of this file is marked where it stands, with a pointer to this entry, and is not rewritten.

**What changed.** Software and documents only. No hardware, no gate, no owner decision.

### Corrections to the entries above (each one is marked where it stands)

1. **The count of nulls.** `head-plc/ladder/axis_pins.json` holds 35 null bench facts: the family, the start timeout, the ramp unit, 16 direction polarities and 16 ramp registers. The generator's refusal lists 18 of them (the family, the start timeout and the 16 polarities), because it checks the ramp fields only once the family is DRVI. The "later still" entry called the 18 "nulls", `docs/HARDWARE-FINDINGS.md` §25.15 said the table "keeps its 18 bench facts null", and `docs/HEAD-PLC.md` §11.1 said "Every bench fact stays null (18)". All three now say 35 null fields and a refusal that lists 18. The 2026-11-02 evidence entry ("later the same day") said its new test checks a refusal with "exactly the 18 bench facts", and `docs/HEAD-PLC.md` §10.5 said the same in its "Generator tests" row; both are marked to say the refusal lists 18 of the 35. No value in either pin table changed.
2. **The `⚠` line that was extended.** In the "later still" round, the `head-plc/INTERFACE.md` §11 line "- ⚠ DOC and CHAT evidence passes no gate. This file contains no row tagged MEASURED." was extended with ", and neither does a best-estimate value (section 7.2)", while that entry says that no `⚠` note was rewritten. The extension made the note stronger, not weaker, but `CLAUDE.md` allows a `⚠` note to be rewritten only to track a confirmed hardware change, and there was none. The line is restored word for word to its earlier text, and the added clause stands on its own new line directly below it: "- ⚠ A best-estimate value (section 7.2) passes no gate either." Adding a `⚠` note rewrites none, so the statement of the "later still" entry that no `⚠` note was rewritten is true again. That statement is left as written: its line carries the `⚠` character, and a line that carries it is not reworded.
3. **The "Written with this entry" list of the "later still" entry was incomplete.** The same commits also wrote: in `head-plc/INTERFACE.md`, the §7 RANGE bullet and the §11 `⚠` line of item 2; in `docs/HEAD-PLC.md`, the §10.5 ramp-conversion row; in `head-plc/ladder/DEVICES.md`, §4 (the unused range became `D1116-D1199`); in `head-plc/bench/BENCH-FA.md`, besides card T18 and T3 step 16, T8 step 10, T15 steps 3, 6, 6b, 6c and 8, and T16 step 3; and in `head-plc/bench/RESULTS-FA.md`, the rows T3-21 to T3-23, T8-11, T15-16 to T15-20, T16-13, T18-01 to T18-12 and T18T-01 to T18T-13. `docs/HEAD-PLC.md` §10.4 already listed every one of those bench steps except T15 step 8.
4. **The DRVI count range citation.** `docs/HARDWARE-FINDINGS.md` §25.15 gave §25.6 as the evidence for the count range ±999,999 with 0 excluded, labelled DOC, and the "later still" entry, `docs/HEAD-PLC.md` §11.2 and `head-plc/INTERFACE.md` §7.2 repeated the label. §25.6 names DRVI's count operand but gives no range, and the only ±999,999 in §25 is PLSV's frequency operand (§25.5, p.58). The range's only citation in the repository is `head-plc/ladder/axis_pins.guess.json`, which gives the manual's pp.51 to 54. The evidence cell of §25.15 now points at those pages, and the other places say that §25 does not record the range. The manual is not in this repository and those pages were not re-read for this correction, so the value and its label in the guess file are unchanged and stand as the guess file's claim. Bench T5 settles it either way.
5. **The drawing that lacked the banner.** The "later still" entry said the build "carries its guesses in its file name and in two banners", but the drawing `head-plc/ladder/head_v0.guess.ladder.txt` carried neither banner, and its header still said that module B was blocked and not drawn. The drawing now carries the BEST-ESTIMATE banner and the note under it, a header that says module B is present, module B's own header as written in the IL, and the GUESS, NOT MEASURED note on the rung with the four `CAP_*` lines. The claim now holds for the drawing as well as for the IL.
6. **The busy-flag latch defect, found in the generator, and the reason-4 refusal that closes it in the build.** Module A refuses a move while the axis's contract BUSY bit is ON, but an abort clears that bit at once, and opening the drive contact is a decelerated stop (DOC, `docs/HARDWARE-FINDINGS.md` §25.7), so the channel's hardware busy flag can still be ON when the next request of the same axis arrives. With the guessed ramp range that deceleration can last up to 5 s if the `+9` pulse stop command does not stop the train at once. As generated, module B would then latch the old busy flag as the new move's start and report the old train's end as FIN: a completion for a move that had not pulsed. `docs/HARDWARE-FINDINGS.md` §25.15 had said of this case that "the build adds nothing here", and that bullet is marked corrected where it stands. The generator now refuses such a request on every family and unit. In the best-estimate build it is reason 4, `REASON_BUSY`: `PFAULT`, then FAULT_CODE PULSE_ENGINE (1) at the next scan, reason 4 left in `D1100+a`, and DONE and ABORTED cleared. That is the same path as reason 1, so it latches a stop with cause FAULT and the host must CLEAR_FAULT. In addition, the pulse-seen latch may only be set in a scan where the drive rung can have run (its rung carries `ANI` of the REQ coil), so a busy flag that is ON in the request scan is never taken as this move's start. `head-plc/host/mock_plc.py` models the refusal (`guess_decel_on_abort`). This is the build's behaviour as this repository wrote it, not a fact about the board: how long a channel stays busy after an abort is a question for bench T8 and T15.
7. **The R8 conflict on Y4 and Y6, and the bench driver's refusal.** Rule R8 (`docs/HEAD-PLC.md` §6.1) allows no COM2 setting until the bench shows what `D8410` to `D8419`, `M8438` and `D8438` hold, so those words are treated as read-only. Yet on a move of axis 4 (Z5, channel Y4) the build writes `D8412`, `D8413` (a 32-bit write that covers `D8414` too), `D8418` and `D8419`, and on a move of axis 6 (Z7, channel Y6) it writes `D8438` inside that span (its other writes, `D8432` to `D8434` and `D8439`, lie outside it). The "later still" entry recorded these writes (its item 4) without setting them against R8. Until hamed resolves the COM2 collision (row T15-14) and changes R8, no move on axis 4 or 6 goes through the best-estimate build. `head-plc/tools/plc_bench.py` refuses MOVE_REL, MOVE_ABS and the T18 card on axes 4 and 6 before anything is read or written for the move, with a message that names R8 and the COM2 words, and with no override; it still reads the status of those axes, and SET_COUNT on them, which writes no channel word, stays allowed. The build itself does not refuse such a move, so GX Works2 or any other writer can still request one; the note under the build's top banner, in the IL and in the drawing, now says so. That is recorded here as a bench rule, not as a protection. The words those moves write lie in the span R8 keeps untouched; `docs/HARDWARE-FINDINGS.md` §25.4 names `D8410` to `D8416` as RS2 channel-2 registers, lists `D8419` with its scope unstated and gives `D8438` to COM2 as an error code, and does not name `D8418`. Places that had said the manual gives every one of those words, or the whole of `D8410` to `D8419`, to COM2 now say this, except the two pin tables `head-plc/ladder/axis_pins.json` and `axis_pins.guess.json`, whose text is left as written because their hashes are embedded in the build's banners; §25.4 is what holds.
8. **Other corrections of this review, each a refusal or a wording fix.** `gen_axis_blocks.py --guess` refuses to mix the guess file's millisecond-path `d_block` or `ramp_reg` with any ramp unit other than "ms", and `check_table` refuses a `ramp_reg` in `D8000` to `D8511` under pulses/s^2, so a 32-bit ACCEL can no longer be written across the two time words. `check_il_parity.py` takes module B to be the rungs between its insertion markers, by position, not by the letter of the rung id, and its relaxed device rule is tested against a misplaced rung. The module B header says "DIR is set one scan before the first pulse" only for PLSY; for DRVI it says that DDRVI drives DIR itself and that the setup time is the clone's (UNKNOWN). The best-estimate module B header no longer calls its guessed values facts. The note under the top banner, which this review added to the IL and the drawing, says that the IL is generated by `gen_axis_blocks.py --guess` and the drawing from the IL by `check_il_parity.py --draw`, and that neither is edited by hand; it also names, computed from the pin table actually used, each axis whose move writes inside rule R8's span (axes 4 and 6 for the committed tables), and it is absent for a table that writes no channel word. The `CAP_*` note added to the drawing (item 5) does not call a ceiling typed into the IL a guess. The estimated size moved from about 11,600 to about 11,700 program steps with the reason-4 rungs. `docs/HEAD-PLC.md` §11.2 said bench T15-20 tests the base words (`+2`, `D8342` for Y0); no bench step varies them, and they stay a guess. The step estimate inside `axis_pins.guess.json` (module B "about 4,200 more", "about 11,600 in all") is now stale by about 1% and is left as written, because that file's hash is embedded in the build.

### What this changes in safety terms (none of it is a safety function)

1. **A move sent to a channel that is still running an earlier train now ends as a latched PULSE_ENGINE stop instead of a false completion.** That removes one way for the build to report DONE for a move that never ran. It is an interlock in a ladder for an uncertified device, written by the same author as its tests and its model, and it has not run on any PLC.
2. **The bench driver now refuses moves on two of the sixteen axes.** It is a guard in a laptop program. The build still moves those channels if anything else asks it to.
3. **The `⚠` line restored and the `⚠` line added change no residual and soften nothing.**

### What this does not change

- **No gate closes, and no safety function is added.** G0 to G8 stay NOT PASSED. Fitting the PLC to the head stays **NO-GO** until they pass; bench evaluation of the board alone, nothing of the machine connected, on a separate laptop, stays "proceed". A guessed value never passes a gate.
- `head-plc/regmap.json`, the layout id (0x0195, 405), `head-plc/host/plc_link.py`, `head-plc/ladder/head_v0.il.txt` and both pin tables are unchanged. Every opcode, code and rejection order of module A is unchanged; reason 4 is a private word of module B for the GX Works2 monitor, not a contract code.
- **A stop still reaches no head device today,** a stop must still reach three controllers over three links, and the arm gate and admission check stay per command, not per link.

### Owner decisions

None taken or implied. Two decisions stay open: hold or drop the vacuum on a stop, and the stop and E-stop arrangement for the head (blocking or queued writes was decided at 12:10 UTC: queued). One item now waits for hamed: resolving the COM2 collision on Y4 and Y6 (T15-14) and, with it, whether rule R8 changes. Until then no move on axis 4 or 6 goes through the best-estimate build.

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server, and the PLC's limit flags are program bits that this build does not drive). `UnverifiedRotationFeedback` stays active, and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- Open items carried unchanged: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated; the hold-or-drop decision and the stop and E-stop arrangement for the head are open owner decisions; a stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note is softened by this entry. One `⚠` line of `head-plc/INTERFACE.md` §11 is restored word for word to its text before the "later still" round, and one `⚠` line is added below it (item 2); no other `⚠` line in the files written with this entry is changed.

**Not run, not fitted.** The code of this round runs only in its Python tests, on the repository's model of the ladder and on loopback. Nothing was compiled in GX Works2 or run on the PLC or on any PLC. No packet was sent to any machine address, and no hardware was powered, connected or measured. The PLC is in its box.

**Written with this entry (same branch, same day), in this order.** This entry and the marks it puts in the earlier entries of this file; `docs/HARDWARE-FINDINGS.md` §25.15 (the null count, the drawing note, the count-range citation, the R8 bullet, the busy-flag bullet and a closing pointer); `docs/HEAD-PLC.md` (a header note, the §10.5 rows on the pin table and on its tests, §11.1, §11.2, §11.3 and §11.5); `head-plc/INTERFACE.md` (§7.1, §7.2, the §11 `⚠` line restored and one added, and a §12 row); `head-plc/ladder/LADDER-README.md` (§1, §3, §4, §7 and §9, and its counts), `head-plc/ladder/DEVICES.md` (§3, the §8 introduction, §8.1 and §8.2) and `head-plc/README.md`; the bench documents `head-plc/bench/BENCH-FA.md` and `head-plc/bench/RESULTS-FA.md`; then the code: `head-plc/ladder/gen_axis_blocks.py`, `head-plc/ladder/check_il_parity.py`, `head-plc/ladder/test_gen_axis_blocks.py`, `head-plc/ladder/head_v0.guess.il.txt` and `head-plc/ladder/head_v0.guess.ladder.txt`; and the tools: `head-plc/tools/plc_bench.py`, `head-plc/tools/test_plc_bench.py`, `head-plc/host/mock_plc.py` and `head-plc/host/test_mock_plc.py`. Nothing in them is MEASURED and none passes a gate.

## 2026-11-02 (design, software only, nothing fitted) — head backend selection and head-PLC host integration: the design is recorded before its code, a software stop reports an outcome per controller, and fitting stays NO-GO

**The instruction.** At 11:56 UTC hamed wrote «بنویس کامل / میخوام در نهایت هماهنگی با کنترلر حرکتی zmc باشه» ("write it completely; in the end I want it coordinated with the ZMC motion controller"), and at 11:58 UTC «اره دیگه چون الان ما کنترل حرکت گانتری و هد روی Zmc303X هستش / و حرکت نازل ها پایین و بالا و چرخش و کل کنترل نازل ها با این برد جدید» ("yes, because the gantry and head motion control is now on the ZMC303X, and the nozzles' up and down movement, rotation and all nozzle control go to this new board"). The entry marked "later again" above, which recorded the bench driver, read those two messages as: write the bench driver first, then the host integration and the coordination with the ZMC as a separate step, with its own entry here before its code. **This is that entry.** The 11:58 text is read, as it was there, as a description of the target split: the gantry on the ZMC, every nozzle function (Z up and down, rotation and the vacuum valves) on the new PLC, and the server coordinating both. It is **not** read as a decision to fit the PLC to the head, as a change to any gate, or as an answer to an open owner item. Logged before `docs/HEAD-BACKEND.md`, the amendments to `docs/HEAD-PLC.md`, the notes under rules H3 and H12 in `head-plc/INTERFACE.md` §4.8, `docs/HEAD-PLC-GATE.json` and that file's test, as the standing rule above requires.

**What changes.** Software design only. No hardware, no gate, no owner decision. Step S0 of the design writes documents, one committed gate file and that file's test. No existing program file changes: `webui-server.ps1`, `cycle.ps1`, `camera_service.py`, the launcher, the Rust crates and the code under `head-plc/` stay exactly as they are.

### What the design is

The whole design is `docs/HEAD-BACKEND.md`; this is a short summary. Every item below is a PROPOSAL until the step that writes it lands, and none of it is a safety function.

- **Which head the server drives.** A per-machine file, `head-backend.json`, sits beside `machine-state.json` and is gitignored. A missing file means `vendor-udp`, with no change in behaviour. The server resolves it once, at startup, to one of five values: `vendor-udp`, `plc-sim`, `plc-bench`, `plc-t13` or `refused`. A sixth mode, `plc-machine`, exists in the code but resolves to `refused` while the gate says NO-GO. A change takes a restart, no route or UI control changes the backend, and nothing ever falls back from the PLC to the vendor path or the other way.
- **The gate and the modes.** `docs/HEAD-PLC-GATE.json` is committed with the verdict NO-GO, G0 to G8 each `open`, no T13 window, no bench session, `r7_hb_ok` false and no entry hash. `plc-sim` needs a loopback PLC address and no machine evidence, and runs against a mock PLC; it is the CI and dev-PC mode. `plc-bench` needs a literal PLC address outside the three machine subnets (the /24s of the ZMC at 192.168.0.11, the gantry board at 192.168.1.116 and the burned head board at 192.168.2.116), a bench session that hamed has entered in the gate file (step S16), and no machine evidence; it drives a real PLC on the bench with the machine absent; nothing of the machine, its head wiring, supply, drivers and motors included, is connected to it until Part A is done (R1) and G1 to G3 pass, and no head motor before G0; a bench driver or motor is connected only as card T14 allows, after G0 to G2 (`docs/HEAD-PLC.md` §1.2, §6.1 R1, §7 and card T14; the single rule of `head-plc/bench/BENCH-FA.md` is stricter and connects nothing of the machine until the gates pass), which this mode cannot check; the server lowers no Z there (a bench Z-down goes through `head-plc/tools/plc_bench.py` only). `plc-t13` needs a literal PLC address outside the three machine subnets and is allowed only inside a committed T13 window of at most 120 minutes. The window is checked at startup and again on every tick; when its end passes, the running server enters a safe state and latches `refused`, which only a restart leaves. Inside the window the ZMC and the gantry board may be present, the stop connection writes STOP_REQ, the main connection only reads, and there is no queued head write, no heartbeat, no ARM and no gantry motion. A T13 window puts the board on the machine PC's network beside the live ZMC and gantry board. `docs/HEAD-PLC.md` §7 connects nothing of the machine to the board until Part A (R1) is done and G1 to G3 have passed, and the single rule of `head-plc/bench/BENCH-FA.md` connects nothing of the machine, naming the machine computer and the machine network among it, until the gates (G0 to G8) have passed, with no exception; T13 cannot wait for all of them, because G6 needs T13. Rule R4 of `docs/HEAD-PLC.md` §6.1 (also R4 in `head-plc/bench/BENCH-FA.md` §3) puts bench work on a separate laptop, and §1.1 of `docs/HEAD-PLC.md` says to use a separate laptop, not the machine PC, while T13 runs the host stop path on the machine PC. Whether and how those rules admit the T13 link to the machine PC is hamed's reading and is open (decision 9); no T13 window is committed before he records it, and in any case not before Part A is done and G1 to G3 have passed. The mode checks neither. Neither hamed's reading nor Part A has a field in the gate file. G1 to G3 could be checked through the gate file's per-gate fields, but those are recorded as `pass` before the overall verdict only if hamed takes decision 12 (step S14's drop already waits on such a record for G3). Whether `plc-t13` should then also require G1 to G3 recorded as `pass` is open under decision 9. `plc-machine` needs the verdict GO and a matching entry hash (see "The gate record" below), so it is unreachable today. Anything else resolves to `refused`: head outputs and Arm are refused, and the gantry keeps its `vendor-udp` rules. In `plc-sim` and `plc-bench`, `Try-ConnectZmc` refuses itself, and the first sign of the machine (a ZMC connection, a local network address on one of the three machine subnets, or a gantry board report) enters a safe state with cause `head_backend_evidence` and latches `refused`.
- **The sidecar and its two connections.** A Python process, `head_link_service.py` at the repository root, is started and supervised by the server under a `plc-` backend only. It reuses `head-plc/host/plc_link.py` unchanged, through a subclass, `HeadLink`, that overrides `send_stop()` (it writes nothing and reports the stop leg's ACKNOWLEDGED verdict, from the server's STOPACK, once) and `open()` (so that nothing, not even a heartbeat beat, is written before the contract check). It holds two PLC connections: #1 `main` (the queue of owner decision A, the status poll, the gantry-token arbiter and the checks made immediately before each write) and #2 `hb` (a leased heartbeat). The heartbeat beats only while all of these hold: the server's main thread has renewed its lease within the timeout (1500 ms), the sidecar's own self-check passes, and either the PLC is armed with no stop since that ARM or a Reset window is open (capped at 60 s). When any of them fails, the beat stops and the PLC's watchdog is designed to abort: a host that stalls or dies stops the head by failing to beat, without having to act, provided the PLC's watchdog works as `head-plc/INTERFACE.md` §5.2 says, which is unproven until G6 (residual 11). A host that keeps renewing the lease while misbehaving is not caught this way. The server talks to the sidecar over a loopback line protocol (HL1) on a non-blocking socket.
- **The stop leg, shared through `Fire()`.** A C# 5 static class, `SmtHeadPlc.V1.HeadPlcStopLeg`, in the server process (`webui-server.ps1`), holds connection #3 `stop`. Its `Fire()` sends a loopback nudge to the sidecar and then one pre-built STOP_REQ write on #3. It never reads, never waits for a reply (it waits at most 5 ms for its own send lock, and a contended send is coalesced into the keeper's write), and never takes a PowerShell lock. `Invoke-Stop` and the 8081 stop door share #3 through `Fire()`, and in both the PLC leg goes before the other legs (the door fires before it takes its lock). A background keeper thread reconnects #3, reads it once a second to catch a half-open connection, reads the stop back, gives the H12 verdict, and sends the second of H12's two writes only if needed (deviation 4 below). Arm is refused while #3 is down (`head_plc_stop_leg_down`). A loss of #3 while the machine is armed does not disarm it in this design: until the keeper reconnects, the head leg of any stop is NOT SENT, and a stop then reaches the head only through the heartbeat it ends; the PLC's watchdog is designed to abort when the beat stops, which is unproven until G6 (residual 11). Whether such a loss should enter a safe state is open (decision 16).
- **The gantry token and the `Zmc-Exec` backstop.** The sidecar grants the gantry token only when every fitted, non-parked Z is at count 0 with a valid count, not busy, not faulted and not suspect; every parked nozzle carries a current declaration; the PLC status and the lease are fresh; no Z command is queued or in flight; and no Z token is out. Every raw gantry MOVE site asks for the token first and checks afterwards whether the backstop refused the move. `/api/gantry-board/init`, which sends the vendor X/Y parameter frames, also needs the token and is refused while a ZMC is connected. While the token is not held, the backstop inside `Zmc-Exec` refuses, without calling the dll, every command that matches its list of motion verbs: MOVE and every verb that begins with MOVE, VMOVE, FORWARD, REVERSE, DATUM, CONNPATH, CAMBOX, CAM, MHELICAL, MSPHERICAL and ADDAX (design §5.1). A verb outside that list is not caught, and neither is a listed verb written with a prefix (for example `SINGLE_MOVE(`). Today the server sends no motion verb outside that list apart from the Y2 relink's `CONNECT`, which is left off the list on purpose (see the differences below).
- **The Z-down gate.** A Z move with a downward component is submitted only when the ZMC is connected, axes 0 and 1 read idle, axis 2 reads linked with zero speed, no gantry target is awaited, a settle time has passed since the last gantry MOVE, no gantry token is held or asked for, the same nozzle's R is not busy, and the nozzle has a known height and is not parked.
- **Strict and pending beliefs.** Under `plc`, a Z of unknown height is believed down; a Z with a queued or in-flight move is believed at the deeper of its old and target heights; a pending vacuum-on counts as on; and a vacuum-off counts as on until the PLC's output word reads 0.
- **The 12 `Send-Head-Udp` call sites.** The vendor function stays, behind one guard line that fails closed under any backend but `vendor-udp`: a vendor frame that reaches it under `plc` is a missed branch, and it is recorded as a frame that did not leave. Each call site is handled under `plc`: most by an early, typed PLC branch, while the second and third blow sites (8 and 9 of design §3.3) get none, because everything that reaches them is refused first (the blow plan before its run, the purge at its top, and the first blow site itself); if either is reached anyway, the guard fails closed. The vacuum, Z and rotation sites submit typed operations to the queue; the parameter frames are replaced by `write_config` inside the PLC arm sequence; and the two stop sites send no head frame, because the head leg of a stop is `Fire()` on #3 and the stop never enters the queue. Under `plc` the blow, the purge and the upper lamp are refused, HOME is never sent, and a plan naming a nozzle above the PLC's eight is refused.
- **Scale.** `plc.z_pulses_per_mm` and `plc.r_pulses_per_deg` start empty, and every PLC motion is refused (`head_scale_unset`) until hamed sets them. The PLC arm sequence is refused the same way while `plc.z_pulses_per_mm` is empty, because the Z limit it writes is computed from it, and the sidecar never fills a missing config word from its own defaults, except CFG_Z_LIMIT_HI, which the CFG line does not carry and which keeps ArmConfig's default 0 (the top), as design §2.3 records and §4.4 relies on. The vendor board's 100 pulses/mm and 17.778 steps/deg described the vendor's drivers and are not inherited: inheriting them would be a fabricated calibration.
- **Arm and Reset.** Under `plc`, `Invoke-Arm` runs the PLC arm sequence first, before it releases the feeder and door halts or sets `armed`, so a refused PLC arm releases nothing. The ARM button never clears a latched FAULT (reset is not fault-clear); only Reset clears one, after its dialog has shown it.
- **Steps.** S0 to S18, each small, tested and green on CI, with `vendor-udp` the default and byte-identical throughout. S0 is this record and the documents written with it, and S1 to S15 need no hardware. S16 (bench enablement), S17 (the T13 window, then T13) and S18 (the gate flip) need hamed, and so do one sub-item of S10 (decision 5), the two decisions to be recorded before S11 merges (15 and 17) and the drop half of S14 (G3).

### The new stop model

- A software stop gets three legs, the ZMC, the gantry board and the head, and each records an outcome with its reason: ACKNOWLEDGED, SENT NOT CONFIRMED or NOT SENT. The stop record carries an `acknowledged` count out of 3, shown on the page, in `/api/status`, in the journal and on the server console; the door's answer and the Reset dialog show each leg's outcome.
- **The ZMC leg.** ACKNOWLEDGED only when `RAPIDSTOP(2)` and `WDOG=0` both returned 0. The verdict comes only from those two return codes, captured additively where the stop core already makes the calls (`Disable-Drives` and `Send-StopRapid`); no new ZMC call is added to the stop path. A return code of 0 means the ZMC executed the commands, not that the axes stopped.
- **The gantry board leg.** Never ACKNOWLEDGED, because the board acknowledges nothing. SENT NOT CONFIRMED when every frame of the leg left this PC; NOT SENT, with the list, when any did not.
- **The head leg.** On `vendor-udp` it is never ACKNOWLEDGED either, and today its frames go to a board that burned on 2026-10-29. On `plc` it is the H12 verdict read back on #3: ACKNOWLEDGED only when STOP_LATCHED is set, STOP_REQ reads 0 and this stop is evidenced as consumed, computed exactly as `plc_link.py` computes it, with test vectors pinned to that file's hash.
- So **at most 1 of 3** legs is acknowledged on `vendor-udp` (the ZMC leg), and **at most 2 of 3** on `plc`.
- **What it closes, and what it does not.** This closes "nothing models a stop accepted by two of three controllers" **in code**, once step S4 (the vendor path, 1 of 3) and step S6 (the PLC leg, 2 of 3) have landed. It does not close it physically. An acknowledgement is a latch read back or a return code, not a measurement that anything stopped, and run-on after an abort is clone-dependent. The E-stop remains the only stop known to reach all three controllers, and it needs a person.
- **Order.** The PLC leg goes first in both stop orders, because it is a non-blocking write on a connection that is already open. The ZMC and gantry board legs follow, unchanged in order and in content. Under `plc` the head's vendor frames are recorded as not applicable, never as sent and never as not sent. The stop text under `plc` begins `SOFTWARE STOP (head PLC): `, is built from the legs, and keeps the sentence "WARNING: 106r is inferred, not proven - use the E-stop if anything keeps moving." word for word, because `106r` still goes to the gantry board.
- **S0 itself changes no stop.** Every stop behaves today exactly as it did before this entry.

### The new interlocks

- The gantry token, the `Zmc-Exec` backstop, the Z-down gate, the strict and pending beliefs, and the checks the sidecar makes immediately before writing each queued item: a move on an axis whose bit is set in the PLC's busy mask (D119) is refused, and for `plc.abort_hold_ms` (default 5000 ms, INFERRED; T8 and T15 may shorten it) after an observed STOP_EPOCH advance, so is a move on an axis whose ABORTED bit is set; a stop clears D119 in the same scan, so D119 cannot show a pulse train that runs on after an abort, and neither check rules out the best-estimate build's reason 4 (a move that still meets run-on is refused with a latched PULSE_ENGINE fault and a stop); reason 1 (outside the 7.2 window) is prevented by the server's own window check before submit (`head_plc_window`); a move on axis 4 or 6 is refused (rule R8), and so is a SET_COUNT on them, which is this design's parking choice (decision 17), not R8: SET_COUNT writes only the module A mailbox and no channel word (`docs/HEAD-PLC.md` §11.5 and the review entry above), and the bench driver allows it; a Z write whose token or gantry epoch is no longer current is refused; a move or a vacuum-on is refused while the lease is stale; an item older than the latest stop is dropped; and every item is refused while a command written before a sidecar restart is unresolved.
- These are software interlocks in this server and in an uncertified PLC, written by the same author as their tests and their models. **None of them is a safety function.**
- They see only what passes through this server. Something other than this server commanding the ZMC (ZDevelop, a stray tool) is not covered. Likewise, a writer that reaches the PLC without the sidecar (GX Works2, `plc_bench.py`) bypasses the token and the dispatch checks.
- "Gantry still" is controller flags plus a timer. Whether `?VP_SPEED(2)` reads 0 on a still follower is not verified (a bench check before step S16); if it does not, the Z-down gate refuses for ever, which fails closed. Racking (Y1 against Y2) stays undetected.

### Deliberate differences from vendor behaviour under `plc`

Each of these is chosen, not inherited, and each is named here so that it is not mistaken for the vendor's behaviour.

1. **A Z of unknown height is believed down.** The vendor rule believes it up. The change applies under `plc` only, and it is a strengthening.
2. **A Z with a queued or in-flight move is believed at the deeper of its old and target heights**, from the moment the move is submitted until it is DONE. A Z-down therefore blocks a gantry move, a feeder stroke or a board move from submission.
3. **The height is recorded at DONE with COUNT_VALID**, from the PLC's count, never from the command. The vendor path records the height when the frame is sent, even if the send fails. A capped up move on an unknown count can be DONE and still record nothing.
4. **Reset raises and declares; it does not home.** HOME is reserved and never sent. A nozzle with a valid count that is not marked suspect is raised by `MOVE_ABS 0`; a suspect nozzle (residual 10) keeps COUNT_VALID on the PLC but is not raised by count. Any other nozzle becomes known only through the operator's tick in the Reset dialog ("I have looked: nozzles ... are at their top stop"), followed by `SET_COUNT 0`. **No home sensor confirms the top**, where the vendor head reset confirmed each nozzle by its sensor report (z1 to zN). That removes a sensor check, so it is hamed's explicit decision (decision 15 below), to be recorded in a later entry here before step S11 merges. An unticked nozzle stops the Reset before any gantry MOVE.
5. **Nozzles 5 and 7 are parked, on a person's look** (decision 17). Rule R8 refuses moves on their Z axes (4 and 6). The design also parks them, by its own choice: no Z or R move, no SET_COUNT and no place in a plan. Each Reset asks the operator to confirm by eye that they are at their top stop; that look is a host-side declaration, and nothing is written to the PLC. The gantry token leaves them out only while that declaration is current, and a PLC restart, an E-stop proxy event or a link loss clears it.
6. **Not available under `plc`:** the blow (`head_plc_no_blow`; a plan that uses it is refused before the run starts), the purge (`head_plc_no_purge`, refused before its vacuum-off so that it never half-runs), `/api/head/z-zero-here` (`head_plc_z_zero_use_reset`), `/api/head/z-timing` (`head_plc_no_z_timing`) and the upper lamp (`lamp_no_driver`). The lower lamp on the gantry board is unchanged. Vision under `plc` therefore runs with the upper lamp dark, an open item for hamed under G3 (decision 14).
7. **The stop core's Y2 relink (`Lock-Gantry`'s `CONNECT`) is not under the gantry token.** It is a gear link, not a positioning move, and `Lock-Gantry` already refuses while `?IDLE(1)` is not -1. Putting it under the token would deadlock one-button Reset (Arm relinks Y2 before any Z is homed) and would reach into the stop core, which relinks right after the stop has revoked the token. Under `plc` the stop core makes no token request.

### Deviations from `docs/HEAD-PLC.md`, amended in the same step

Each is marked where it stands in `docs/HEAD-PLC.md`, with its reason; none is silently rewritten.

1. **§4.6, the translator.** §4.6 says to keep the vendor frame strings as the internal command language, with a translator behind the name `Send-Head-Udp`. The design puts no translator behind that name: `Send-Head-Udp` gets a fail-closed guard, and each call site is handled under `plc`, most by a typed PLC branch; blow sites 8 and 9 of design §3.3 get none, because everything that reaches them is refused first, and the guard fails closed if either is reached. The pure functions that map vendor frames to PLC operations exist for verification only. **Reason** (design §3.1): a translator behind that name would turn every missed branch into a silent PLC write, where the guard turns it into a recorded frame that did not leave. Card T13 of `head-plc/bench/BENCH-FA.md` names its prerequisite as a host integration under the name `Send-Head-Udp`; this design reads it as the host integration of `docs/HEAD-BACKEND.md` (the sidecar's link worker and the stop leg on #3), not as a translator behind that name.
2. **§4.6, the door's session.** §4.6 says the 8081 door needs its own pre-opened PLC session. In the design the door shares the server's connection #3 through `Fire()`. **Reason** (design §2.1, §6.3 and decision 16): `Fire()` never blocks the other caller (a contended send is coalesced into the keeper's write within 5 ms), never takes the door's lock or any PowerShell lock, and runs before the door takes its lock, so a main thread holding that lock cannot delay the head leg. A separate door session would take a fourth host connection, which is the slot G5 keeps for GX Works2 while commissioning.
3. **§4.7, the connections.** §4.7 counts three host connections: main, door and link worker. The design's three are #1 `main` and #2 `hb` from the sidecar and #3 `stop` from the server, with the door on `stop`; GX Works2 takes a fourth slot while commissioning. **Reason:** the heartbeat keeps a connection of its own, so a stalled queue cannot stall the beat (rule H3 of `head-plc/INTERFACE.md` §4.8), and the door sharing `stop` keeps the count at three plus GX Works2, which is what G5 asks for. If the clone serves fewer than four connections, G5 fails; a heartbeat interleaved on #1 would weaken H3 and is decision 13. The wording of G5 is not changed.
4. **§4.5 and rules H12 and H15 of `head-plc/INTERFACE.md` §4.8, as implemented.** The stop never enters the queue. STOP_REQ goes on #3, opened in advance in the server process and written by `Fire()` with no read first; the keeper reads it back and gives the H12 verdict. The design departs from H12 in two ways and from H15 in one. **First, one extra write:** when the sidecar sees its parent (the server) die while the PLC is armed, it writes STOP_REQ once on #2, beside the watchdog starvation that follows anyway. **Reason** (design §7.3): #3 belongs to the server, which has just died; of the sidecar's own two connections, #1 may be mid-transaction with a poll or a queued write, while #2 is idle because the beat stops once the parent is dead, so the write goes on #2. The watchdog starvation that follows is designed to be the primary stop in that case, which is unproven until G6 (residual 11), and this write is an extra. **Second, a single first write:** H12 writes STOP_REQ = 1 twice before any read; `Fire()` writes it once, and the keeper sends the second write of `stop_door_writes = 2` only if needed, after reading the reply (the condition is pinned in step S5). **Reason** (design §2.1 and §6.3): `Fire()` must make one non-blocking send and never wait for a reply (its only wait is `Monitor.TryEnter(_sendLock, 5)`, at most 5 ms). **Third, a wider H15 window:** rule H15 of `head-plc/INTERFACE.md` §4.8 puts the window between the last generation check and the bytes leaving at microseconds; here the nudge goes to the sidecar before the STOP_REQ bytes, the sidecar stops dispatching only once it has read a stop signal (the nudge first; HL1 `STOPPED` and an observed STOP_EPOCH advance if the nudge is lost), and a write it has already started still completes after that (recorded in `docs/HEAD-PLC.md` §4.5). That is send order on two different sockets, not receipt order: a write the sidecar has already put on #1 can still reach the PLC before STOP_REQ does, or after it. One that arrives first executes: the stop aborts a move that is still running (a move that has already finished stays done, and any run-on is UNKNOWN until T8 and T15), a SET_COUNT stays in effect, and a valve-on stays on under the hold policy (decision 1; under drop the stop turns every valve off; `head-plc/INTERFACE.md` §5.1). One that arrives after the latch is refused if it is a move, a SET_COUNT or a valve-on, while a valve-off or a DISARM is still accepted (`head-plc/INTERFACE.md` §4.5 and §4.6), so under hold a vacuum-off already in flight can still drop a held part after a stop. What the nudge guarantees is narrower: once the sidecar has read it, no new write is dispatched (design §6.3). This departure is part of decision 16 and is hamed's to accept or refuse. None of it is a safety function.
5. **§10.5, "Host integration (4.6) starts only after G5 and G6."** Amended: the host integration may now be written and tested, offline (against a mock PLC and the simulator) and then on the bench, before G5 and G6 (S0 writes documents, the gate file and its pin test; no host-integration code exists yet); nothing becomes usable on the machine before G5, G6 and the gate file say GO, except the stop-only `plc-t13` mode inside a committed T13 window of at most 120 minutes (see "The gate and the modes" above), which T13, and so G6, needs. The closing sentence of §4.8 ("Host integration is a later stage, after the bench results") is amended the same way, and so is the §9.2 bullet that lists host integration as blocked until the bench results. **Reason:** bench T13, which G6 needs, can only run once a host integration exists (card T13 in `head-plc/bench/BENCH-FA.md` is headed "only after host integration", and the owner's-decision entry above on queued writes says the same), so holding the host integration until after G6 would make G6 unreachable. Writing and testing code moves nothing on the machine, and `plc-machine` stays refused while the gate says NO-GO.
6. **§4.6, the ICMP gate replacement and the tests.** §4.6 says to replace the head ping with a dedicated link-worker runspace and to synthesise the head reports `Invoke-HeadInit` waits for. In the design the check becomes `Get-HeadPlcProblem`, dispatched from `Get-HeadBoardProblem` (design §1.2). The link worker is the sidecar process, not a runspace (design §2.1). `Invoke-HeadInit` gets an early PLC branch, `Invoke-HeadInitPlc`, instead of synthesised reports (design §4.2), and a PLC restart arrives as the sidecar's HL1 `RESTART` line (design §2.3). §4.6's list of tests that must change is narrowed: under `vendor-udp` the guard does nothing, so the 16 stand-ins of `Send-Head-Udp` are not edited (design §9.2). **Reason** (design §4.2): a synthesised z1 to zN report would claim a home-sensor event that no sensor made (residual 13), and the PLC's own status and tickets carry what the server needs.
7. **§4.4, and rule H3 and §5.2 of `head-plc/INTERFACE.md`, the heartbeat.** §4.4 says the independent-worker heartbeat does not catch a hung request thread. H3 asks for a link worker independent of the request thread that adds 1 to HOST_HB every period and starts before any command, and §5.2 says the heartbeat must come from such a worker. In the design the heartbeat thread runs in the sidecar but beats only while the server's main thread has renewed its lease within the timeout (1500 ms), the sidecar's self-check passes, and either the PLC is armed with no stop since that ARM or a Reset window is open (design §7.1). It therefore depends on the request thread on purpose, and nothing beats while the server is disarmed and no Reset window is open (inside the window, at most 60 s, the beat runs while the server is still disarmed), which leaves the PLC watchdog-tripped as its rest state. A main thread that is truly stuck stops the beat and is designed to trip the PLC watchdog, which is unproven until G6 (residual 11). An executor that keeps running but leaves a nozzle down is still not caught. The note under the independent-worker bullet of §4.4 records this, and so does a note under H3 in `head-plc/INTERFACE.md` §4.8; H3 itself is unchanged. **Reason** (design §0.1 and §7.1): a hung PowerShell process must not keep the head armed, and an independent worker keeps beating while the request thread is hung (`head-plc/INTERFACE.md` §5.2).

### `gantry.zmc_lost_stops` under `plc`

- The flag defaults to true, and the owner may set it false (this file, 2026-10-20, and the 2026-10-21 step 9 entry). With false, no safe state runs when the ZMC is lost.
- Under `plc` that means the head PLC **stays armed and beating while the ZMC is gone**.
- The E-stop proxy still fires on the ZMC-loss event itself and marks **every fitted Z** suspect anyway (design §4.5, residual 10 below). So only capped Z up moves of at most 2 mm are possible, and a Z-down is refused twice over: for the unknown height, and for the missing gantry state while the ZMC is gone. Valves and R stay available, so a held part stays held. The gantry cannot move without a ZMC.
- **Recommended: true** under `plc` (decision 19), so that a ZMC loss stops the head too.

### Owner decisions

- **Decision A** (2026-11-02 12:10:25 UTC, recorded in the entry "writes to the head PLC go through a queue" above): queued writes through a link worker, and the stop on its own pre-opened connection. The design builds both of its choices (queued writes through a link worker, and the stop on its own pre-opened connection) and does not re-ask it; where it differs from the wording of decision A's entry is set out below. It meets only G6's "decided" clause, and G6 stays NOT PASSED. Two details depart from rule H12, which decision A cites for the stop's connection: the parent-death STOP_REQ goes on #2, not on the stop's own connection, and `Fire()` writes STOP_REQ once before any read where H12 writes twice (deviation 4). Both are part of decision 16 and are hamed's to accept or refuse. A third detail departs from H15, which decision A also cites ("a command issued before a stop is never written after it"): until the sidecar has read a stop signal (the nudge or, if the nudge is lost, HL1 `STOPPED` or an observed STOP_EPOCH advance), and for any write it has already started, a command issued before a stop can still reach the PLC after it (deviation 4). STOP_LATCHED refuses such a write only if it arrives after the latch and is a move, a SET_COUNT or a valve-on, and that is not a safety function (residual 11). It follows from the nudge order that decision 16 puts before hamed, and it is his to accept or refuse. Decision A's entry also says that an unconfirmed command is never re-driven after a stop (H14). That is shorthand. H14's own procedure consumes the stale command under the stop latch, and the design follows that procedure. The server runs that procedure only from the Reset route, and only when the operator's answer names the command's SEQ: it fires a stop, and once that stop is ACKNOWLEDGED, plc_link's unchanged `resolve_stale()` re-drives the stale command once, with the same SEQ and the same content, into the latched PLC (design §2.3, §2.4 and §4.2 step 5). That re-drive happens after a stop. A stale command that the latch does not gate still executes when it is consumed: a DISARM or a valve-off, and the design treats a SET_COUNT as one that may execute too. So under hold, a stale vacuum-off can drop a held part. The Reset dialog names the command first (design §4.3). None of this is a safety function. The decision's entry also says that the caller is never held for the PLC's round trip. In the design that holds for the cycle executor and the stop core. A manual route waits for its ticket (`Wait-HeadPlcTicket`, bounded at 1500 ms and serving the stop on every iteration), and the PLC arm sequence waits, bounded and serving the stop, for its tickets, and so does the raise and declare sequence, Invoke-HeadInitPlc, which the homing and z-home routes run (design §2.4, §4.2, §12.21), so those callers are held up to their bounds. That is decision 21, and it is hamed's to accept or refuse.
- **No decision is taken or implied by this entry.** The design lists twenty-one open decisions for hamed, each with a recommended option (design §12):
  1. Vacuum on a stop, hold or drop: **hold** until G3 defines the target state; drop is built and refused behind the gate.
  2. R7 and the heartbeat: **P1 (beat only while armed or in the Reset window) and P4 (the gate field `r7_hb_ok`, required for the bench heartbeat), with a 30-minute session cap in `plc-bench` only**, then P2 (move HOST_HB to a range proven volatile) after T17; no heartbeat until P4 is recorded.
  3. The PLC address: **a dedicated /24**, never 192.168.0.0/24, 192.168.1.0/24 or 192.168.2.0/24 and never 192.168.2.116, set by hamed at the bench under rule R8, in GX Works2 on a direct cable. The `plc-bench` and `plc-t13` modes already refuse an address inside those three /24s, so choosing one of them needs a design change recorded docs-first, not only this decision.
  4. The lease and watchdog numbers: **keep 1500 ms for the lease and 500 ms for the bench watchdog** until two weeks of `server.main_gap` rows exist, then a lease of max(3 x p99.9 gap, 500 ms) and a watchdog of at least the lease plus 200 ms.
  5. A bottom-camera centring allowance under `plc`: **none** (raise, move, lower again); an allowance would be a weakening.
  6. `z_top_tolerance` above 0: **0** (exact count 0); any tolerance would be a weakening.
  7. STOP_REQ on a mismatched layout: **write it, with the verdict capped at SENT NOT CONFIRMED**.
  8. The E-stop input: **map the E-stop state to a ZMC input** (24 are unread), so that a press is recorded and counts are marked suspect exactly rather than by proxy; a hardware and wiring decision that G0 as worded does not contain (G0(a) only measures what the E-stop removes on the head and decides no rewiring), and it needs its own entry here before any wire is changed.
  9. The T13 window and the T13-04 limit: **a 120-minute window with the operator named**, and the limit set from the vendor-path measurement taken in the same window. Open, with no recommendation: how `docs/HEAD-PLC.md` §7, rule R4 of `docs/HEAD-PLC.md` §6.1 ("Bench work on a separate laptop", repeated as R4 in `head-plc/bench/BENCH-FA.md` §3), the verdict in `docs/HEAD-PLC.md` §1.1 for bench evaluation of the board alone ("Use a separate laptop, not the machine PC") and the single rule of `head-plc/bench/BENCH-FA.md` (which names the machine computer and the machine network) read for the T13 link to the machine PC; no T13 window is committed before hamed records his reading. Also open under this item: whether `plc-t13` should require G1 to G3 recorded as `pass` in the gate file (design §1.4).
  10. A windows-latest PS 5.1 CI job: **yes, for a subset**.
  11. Y4 and Y6 (T15-14): **keep nozzles 5 and 7 refused** until T15-14 resolves the COM2 collision; R8 stays as written.
  12. The gate flip: **per gate, with evidence links in the gate file**, and the overall verdict only when G0 to G8 all pass.
  13. F1, a heartbeat interleaved on #1 for a two-channel clone: **no**; if G5 shows fewer than three connections, stop and decide then.
  14. The upper lamp under `plc`: **accept a dark upper lamp until G3**, rather than wire a spare PLC output outside the contract.
  15. Z home confirmation, sensor or declaration: **declaration** (option A, labelled "declared at top by operator", with residual 13) until G0 and the bench cards; option B is confirmation by `Z_HOME_RAW` (D123) once its polarity is measured per axis.
  16. The stop and E-stop arrangement for the head, **software half only**: **the arrangement this design implements** (the PLC leg first in both stop orders on #3; the door and the main thread sharing #3 through `Fire()`; `Fire()` writing STOP_REQ once, with the keeper's second write only if needed; `Fire()` sending the nudge before the stop bytes, which is send order only, so H15 is not met: until the sidecar has read a stop signal (the nudge or, if the nudge is lost, HL1 `STOPPED` or an observed STOP_EPOCH advance), and for any write it has already started, a command issued before the stop can still reach the PLC after it, over a window wider than the microseconds H15 states (a departure from H15, deviation 4); the parent-death STOP_REQ on #2; active watchdog starvation as the backstop for a host that stalls, and on the server's death as the primary stop with that #2 write as an extra, but not for a host that keeps renewing the lease while misbehaving, and unproven until G6 (residual 11); the E-stop the only stop known to reach all three controllers). The alternatives are a separate door session on a fourth connection, no parent-death write, or `Fire()` writing STOP_REQ twice before any read, as H12 has it. The vacuum on a stop is decision 1, which this item does not decide. Open, with no recommendation: whether a loss of #3 while the machine is armed should enter a safe state, as a loss of #1 does (design §2.8). The hardware half stays open and is not decided by this item: outstanding decision 2 of the 2026-11-01 entry, whose only recorded option is the existing E-stop contact in series with the coil of a contactor that cuts the head driver supply (`docs/HEAD-PLC.md` §3.7), which needs a qualified electrical review and its own entry here first. G0(a) only measures what the E-stop removes on the head today; it decides no rewiring.
  17. Nozzles 5 and 7 under `plc`: **parked** (option A), left out of the gantry token's set only while a current declaration is in force; option B allows SET_COUNT on axes 4 and 6, so that they can join the token set with their moves still refused until T15-14; R8 does not stand in its way, because SET_COUNT writes only the module A mailbox and no channel word (`docs/HEAD-PLC.md` §11.5 and the review entry above).
  18. Z-down at the bench: **the server lowers no Z in `plc-bench`**; a bench Z-down goes through `plc_bench.py`. The alternative would let the server lower a Z with no gantry check, a weakening.
  19. `gantry.zmc_lost_stops` under `plc`: **true**.
  20. `/api/head/z-zero-here` under `plc`: **refused**, with a pointer to the Reset tick. The alternative, `SET_COUNT 0` when armed, would be a second declaration path outside Reset.
  21. Bounded waits that hold a caller: **keep them as designed** (a manual route waits for its ticket up to 1500 ms, and the PLC arm sequence and the raise and declare sequence wait for their tickets, each serving the stop); the alternative is a route that answers `queued` at once and a page that follows the ticket. Decision A itself is not re-asked.
- **Which are new.** Decisions 2 to 10 and 12 to 21 are put to hamed for the first time by this design, though four of them take up older questions: decision 2 takes up the open conflict between cyclic writes and rule R7 (`docs/HEAD-PLC.md` §6.1, R7; `head-plc/INTERFACE.md` §12), decision 8 takes up the E-stop input mapping that has been open since 2026-09-07 (near the top of this file), decision 9 takes up the T13-04 limit, which row T13 of `docs/HEAD-PLC.md` §7 ("a bound the owner sets"), card T13 of `head-plc/bench/BENCH-FA.md` and result row T13-04 of `head-plc/bench/RESULTS-FA.md` already leave to hamed (its 120-minute window and the open reading of the T13 link are new), and decision 14 takes up the lamp question of `docs/HEAD-PLC.md` §9.3 item 7. Decision 16 shares its name with an item open since 2026-11-01 (outstanding decision 2 of that entry), whose only recorded option is hardware: the E-stop contact in series with a contactor on the head driver supply. Decision 16 puts before hamed the software arrangement this design implements, which is new, for him to accept or refuse. Accepting it does not decide the contactor arrangement, and G7's second clause is not met by decision 16 alone. Decision 1, hold or drop the vacuum on a stop, has been open since 2026-10-22 (step 20, item 2) and is outstanding decision 1 of the 2026-11-01 entry. Decision 11 is the T15-14 item that the 2026-11-02 (review) entry above left with hamed.
- **Decision 15 removes a sensor check.** The vendor head reset confirmed each nozzle's top by its home sensor; under the recommended option nothing does. That makes it hamed's explicit decision, not a design default. Decisions 15 and 17 must each be recorded in an entry here before step S11 merges.

### The gate record

`docs/HEAD-PLC-GATE.json` says NO-GO, with every gate, G0 to G8, open. Changing the verdict or a gate needs a commit that carries hamed's decision.

The two marker lines below, the begin marker and the end marker, delimit the future record of hamed's GO for the head PLC. Between them there is one empty line and nothing else, and nothing may be written there while the gate file says NO-GO. When hamed gives the GO, after G0 to G8 have passed (step S18), the GO record is written between the two markers and carries its own date in its own words. The SHA-256 of exactly the bytes strictly between the two marker lines, read as UTF-8 with LF line endings, then goes into the gate file's `residuals_sha256`. The server honours a GO only when that hash, recomputed from this file, matches, so editing the record afterwards invalidates the GO.

`scripts/test_head_backend_resolve.ps1` fails if anything other than spaces, tabs and blank lines is written between the markers while the verdict is NO-GO, if a marker is missing, duplicated or out of order, or if the gate file changes from NO-GO. The two markers appear nowhere else in this file.

<!-- head-plc-gate:begin -->

<!-- head-plc-gate:end -->

### What this does not change

- **No gate closes, and no safety function is added.** G0 to G8 stay NOT PASSED. Fitting the PLC to the head stays **NO-GO** until they pass; bench evaluation of the board alone, nothing of the machine connected, on a separate laptop, stays "proceed".
- `vendor-udp` stays the default, and its behaviour stays byte-identical. `webui-server.ps1`, `cycle.ps1`, `head-plc/regmap.json` (layout 0x0195, 405), `head-plc/host/plc_link.py` and both ladders are unchanged by S0.
- **A stop still reaches no head device today:** the vendor head board burned on 2026-10-29, and the PLC is not fitted. A stop must still reach three controllers over three links, and `smt-contract`'s arm gate and admission check stay per command, not per link.
- The Rust console still sends `106r` to the head board's port 2000 (`smt-link/src/udp.rs:1035`), which today is a stop to a burned board. Step S15 adds a backend check.

### Residuals, as they stand after this entry (restated, not softened)

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server, and the PLC's limit flags are program bits that the best-estimate build does not drive). `UnverifiedRotationFeedback` stays active, and it concerns the R axes whose motors were just swapped. Racking (Y1 against Y2) is undetected. The vendor boards acknowledge nothing. A Z height is a belief: Z is open loop, and a pulse count is a commanded position, not a measured one. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN.
- Open items carried unchanged: the head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump and a held part is unrecorded; output state at STOP is unknown; the burn cause is unknown; the PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated; the hold-or-drop decision and the stop and E-stop arrangement for the head are open owner decisions; the effect of `106r` on a Z lift is unproven, and `106r` still goes to the gantry board under `plc`, so its warning stays word for word in every stop text; nothing models a stop accepted by two of three controllers until steps S4 and S6 land, and after that only in code; a stop must reach three controllers over three links, and `smt-contract`'s arm gate and admission check are per command, not per link.
- Added for the head PLC by this design (residuals 9 to 13 of `docs/HEAD-BACKEND.md`; none is closed by this entry):
  - **9.** The PLC's Z and R positions are commanded counts, not measurements: the axes are open loop, with no encoder. `Z_HOME_RAW` (D123) has an unknown polarity and is not used. Pulses after an abort are clone-dependent. Whether a train runs on after an abort is UNKNOWN until T8 and T15, so the host assumes it can (the build's own record puts it at up to 5 s with the guessed ramp range). In the best-estimate build, a move requested while the channel's hardware busy flag is still ON is refused with reason 4, which latches a PULSE_ENGINE fault and a stop.
  - **10.** Whether the E-stop cuts the head driver supply mid-move is G0(a), and whether unpowered Z carriages fall is G0(b); both are unproven. Either would leave COUNT_VALID set on a count that is wrong, including on axes that were idle. Until G0(a) and G0(b) have both been answered by measurement, and for as long as either answer is yes, every axis alarm, Y2 unlink, ZMC loss, ZMC not answering or ZMC program restart marks every fitted Z suspect, whatever `gantry.zmc_lost_stops` says. The server sees these events only where it checks for them: a ZMC loss and a ZMC that stops answering whatever the flag says, but only while the machine is armed, has a datum set or has the gantry enabled (`webui-server.ps1:9528-9532`), or when a route runs Sync-Hardware-State; an axis alarm or a Y2 unlink only while the gantry is enabled (`webui-server.ps1:9217-9218`); and a ZMC program restart only while a datum is set or while armed with `gantry.zmc_lost_stops` true (`webui-server.ps1:9343`). With the flag false and no datum (a ZMC loss or a ZMC that stops answering clears the datum when the gantry was enabled), a restart marks nothing, and an event that is not seen marks nothing. That is a proxy: an E-stop press itself is recorded nowhere, because the E-stop is mapped to no controller input, and `STOP_CAUSE` (D105) has no E-stop value.
  - **11.** The PLC's interlocks are inside an uncertified device that depends on the ladder, the scan and the pulse engine. They are not a safety function.
  - **12.** Axes 4 and 6 (Z5, Z7) are refused under bench rule R8 until T15-14 resolves the COM2 collision. Under `plc`, nozzles 5 and 7 are parked: no motion, no SET_COUNT and no place in a plan, and the gantry relies on an operator's look at each Reset that they are at their top stop.
  - **13.** Under `plc`, no home sensor confirms a nozzle's top. "Up" is either a commanded count of 0 or an operator's declaration. The vendor head reset confirmed each nozzle by its sensor report (z1 to zN); removing that check is hamed's decision (decision 15).
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note in the code or the documents is rewritten or softened by this entry.

**Not run, not fitted.** Nothing was run against any PLC or any machine. No packet was sent to any machine address, and no hardware was powered, connected or measured. The design was checked by reading the repository at `2ce7b0b`. The pin test `scripts/test_head_backend_resolve.ps1` was not run when it was written, because the machine it was written on has no `pwsh`; it runs in CI (pwsh 7) and on the machine PC under the 32-bit Windows PowerShell 5.1 when `scripts/run_ps_tests.ps1` is run there. The PLC is in its box.

**Written with this entry (same branch, same day), in this order.** This entry; `docs/HEAD-BACKEND.md` (the design); `docs/HEAD-PLC.md` (a header note, the notes under G5 and G7 in §1.3, one note in §4.4, §4.5, §4.6, §4.7, §4.8, §9.2 (one mark), §9.3 item 10, §10.5 and a new §12 pointing to the design); `head-plc/INTERFACE.md` (one-line notes under rules H3 and H12 in §4.8); `docs/HEAD-PLC-GATE.json`; `scripts/test_head_backend_resolve.ps1`. Nothing in them is MEASURED and none passes a gate.

## 2026-11-03 (owner decision, software only, nothing fitted) — decision 15: under the head PLC a nozzle's top is confirmed by the operator's declaration, not by a home sensor

**The decision.** At 02:52:56 UTC hamed tapped option A on the decision card that asked «صفر شدن نازل‌ها در ریست با PLC جدید چطور تأیید شود؟» ("how should the nozzle zeroing at Reset be confirmed with the new PLC?"). The option's label was «تیک اپراتور (پیشنهادی)» ("operator tick (recommended)"). The platform records the tap; the wording of the question and the label is the card's, not text he typed. It answers only what the card asked: decision 15 of `docs/HEAD-BACKEND.md` §12, option A. It answers nothing else.

**What it decides.** Under the `plc` backend, a nozzle becomes `z_homed` in exactly two ways, as `docs/HEAD-BACKEND.md` §4.2 designs them:

- by `MOVE_ABS 0` to a commanded count, for a nozzle whose count is valid and not marked suspect (residual 10); or
- by the operator's tick in the Reset dialog («I have looked: nozzles ... are at their top stop») followed by `SET_COUNT 0`, labelled "declared at top by operator".

**No home sensor confirms the top.** The vendor head reset confirmed each nozzle by its sensor report (z1 to zN) and marked the rest `z_unhomed`. Under `plc` nothing does, and that removal is now recorded here as hamed's explicit decision, which the 2026-11-02 design entry required before step S11 merges. Option B (confirmation by `Z_HOME_RAW`, D123, once G0 or a T-card has measured its polarity per axis) was not chosen. It is not forbidden for ever, but choosing it later is a change recorded in a new entry here first, D123's polarity stays UNKNOWN, and the host does not read D123 for any decision.

**What this means in safety terms.**

- It removes a sensor check. A person's look replaces a sensor's report.
- A tick on a nozzle that is not at its top records a count of 0 where the carriage is lower. Nothing in this system can detect that: the Z axes are open loop, with no encoder, and a pulse count is a commanded position, not a measured one. The gantry token and the Z-down gate decide from the same belief, so a wrong tick defeats both.
- An unticked nozzle stops the Reset before any gantry `MOVE`, as designed. Nozzles 5 and 7 are not covered by this decision; decision 17 is still open.
- **This is not a safety function.** It is a host-side declaration by a person, recorded by software that may itself have failed.

**What it does not do.**

- **No code changes.** `webui-server.ps1`, `cycle.ps1`, `head-plc/` and the Rust crates stay as they are. The Reset dialog and `Invoke-HeadInitPlc` are step S11 and do not exist yet, so nothing behaves differently today.
- **Decisions 16 and 17 are not decided by it.** Decision 17 (nozzles 5 and 7) must still be recorded in an entry here before S11 merges. Decision 16 (the software half of the stop arrangement) stays open, and the hardware half of the stop and E-stop arrangement (the contactor of `docs/HEAD-PLC.md` §3.7) stays open whatever he chooses there.
- **No gate closes.** G0 to G8 stay NOT PASSED, `docs/HEAD-PLC-GATE.json` stays NO-GO, the two gate markers above stay empty, and fitting the PLC to the head stays **NO-GO**.
- **`vendor-udp` is unchanged,** including its z1 to zN sensor confirmation, which today feeds a board that burned on 2026-10-29.
- **The 2026-11-02 design entry is not edited.** It listed decision 15 as open, which was true when it was written; from today this entry supersedes that one item, and only that item. Other statements of the design entry that mention decision 15 as pending are likewise dated, not wrong.
- **Nothing was run, fitted, powered, connected, measured or sent.** The PLC is in its box.

**Residuals, as they stand after this entry (restated, not softened).**

- Unchanged: the E-stop is single-channel and needs a person, and nothing automatic stops this machine except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit; racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; the head leg of every software stop reaches no device today; a Z height is a belief, not a measurement; `UnverifiedRotationFeedback` stays active.
- Residual 13 of `docs/HEAD-BACKEND.md` ("under `plc`, no home sensor confirms a nozzle's top") stays in force and is now the owner's recorded decision rather than an open question. It is not closed.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note in the code or the documents is rewritten or softened by this entry.

**Written with this entry (same branch, same day), in this order.** This entry; then `docs/HEAD-BACKEND.md` (§12.15 gains a "Decided" line, and the two places that call it open are marked in place) and `docs/HEAD-PLC.md` §9.3 item 10 (one line). No statement is reworded and no `⚠` line is touched.

## 2026-11-03 (software, nothing fitted) - step S1: server.main_gap at lease points, vendor golden test

**What this is.** Step S1 of `docs/HEAD-BACKEND.md` (§7.2, §9.2, §10) adds a passive measurement to `webui-server.ps1`, and a test that replays the vendor UDP frames without changing any program file (see "What it does not change"). The measurement runs under `vendor-udp`, the only backend that exists today. A new function, `Note-MainAlive`, is called at the places where a lease would be sent under the head PLC design, called **lease points**: the tick, every iteration of `Test-StopRequested`, and every iteration of `Wait-AxesIdle`. Each call records the time since the previous call, read from the performance counter (`Stopwatch.GetTimestamp`, monotonic), into a ring buffer of 65 536 numbers. Once a minute, at the end of the tick, the server writes one journal row of a new kind, `server.main_gap`, with the largest gap of that minute, its p50, p99 and p99.9, and the number of samples, and starts a new minute. The purpose is to set the head PLC's lease and watchdog numbers from evidence instead of a guess (`docs/HEAD-BACKEND.md` §7.2 and §12, decision 4). It is **not** the gap between ticks: that gap includes the deliberate stop-serving waits of up to 30 s.

**What it is not.**

- **It is not a safety function, and it adds none.** A row of this kind says how long the server's main thread went between two lease points. It does not make the thread answer sooner, notice a stall in time to act on it, stop anything or warn anyone. Nothing in the server reads it to decide anything.
- **It changes no behaviour.** No function's answer changes. No datagram goes to any board, no command goes to the ZMC, nothing is written to any PLC, no fault, refusal or wait is added. The measurement has no connection to the machine.
- **It records a thread, not a motor.** A gap says nothing about where an axis is or what a Z lift did.

**Stop-path functions that gain a guarded call.** The stop path is touched, so it is recorded here before the code, as this file requires.

- `Test-StopRequested`: one call, straight after the check of the second stop door. A STOP the door accepted returns before it, so a door STOP is not counted at that point.
- `Wait-AxesIdle`: one call, straight after its own door check (`Invoke-SentinelStopIfRequested`). **Nothing in production code calls `Wait-AxesIdle` today** (a search of `webui-server.ps1`, `cycle.ps1` and `scripts/sim` finds only its definition; four tests call or stub it), so this call measures nothing until something does. The design names it a lease point, so it is there.
- `Invoke-MachineTick`: one call right after `Update-BoardReports` (the place `docs/HEAD-BACKEND.md` §2.4 gives the PLC link step), and one block at the very end, after `Step-Run`, that closes the minute and writes the row. The block is the tick's own style (its own `try`, a failure recorded through `Write-TickFault`, at most once a minute), so a broken row writer shows once a minute and keeps no other step back.
- No call is added inside the other stop-serving waits (`Wait-IdleServingStop`, `Wait-GantryServingStop`, `Wait-SlicesServingStop`, `Wait-HomeEdge`, `Wait-HomeEdges`, `Exit-HomeSensor`, the head init loop, the Z timing loop, the purge, park, the bottom-camera move and the run-plan poll). Each of them reaches `Test-StopRequested` on every iteration, so each iteration is counted once, by that one call. A second call in them would count every iteration twice and halve every gap.

**The form of every call**: `if ($null -ne ${function:Note-MainAlive}) { try { Note-MainAlive } catch { } }`. It is looked up on the function drive, so a test that loads only some of the server's functions still runs the function it loads, and a failure of the measurement is swallowed and never reaches the stop path. `Note-MainAlive` does nothing at all when its state is absent (the state is made by the server's top level, which tests never run). It writes only into the buffer. It never sorts, never forms a journal row and never throws into its caller. The sort and the journal call happen once a minute, at the end of the tick, never inside a stop poll.

**What each added call costs.** One function-drive lookup, one counter read and a few hashtable reads and writes: tens of microseconds is the expectation, and **it is not measured on Windows PowerShell 5.1**. The machine this was written on has no `pwsh`, and a timing line printed by `scripts/test_main_gap.ps1` is information only, on whatever shell runs it. `Wait-HomeEdge` and `Wait-HomeEdges` poll without sleeping, and the comment above `Wait-HomeEdges` puts every 5 ms of delay at 50 mm/s at 0.25 mm past a home sensor, so a per-poll cost of tens of microseconds is a few micrometres of search travel on that assumption, which is itself unmeasured. Once a minute the tick also pays for copying and sorting the buffer (about 1 200 numbers on an idle server, at most 65 536).

**Known limits of the measurement (recorded so nobody reads more into a row than it says).**

- Timer granularity: a `Start-Sleep` of 10 or 50 ms inside a wait is rounded up to the system timer tick, about 15.6 ms on Windows unless another process has raised the resolution. The p50 of the gaps inside a wait is therefore expected near 15.6 ms, not 10 ms. The counter itself is finer than that; each row carries `hi_res`, whether .NET reports the counter as high resolution.
- A served STOP appears as a gap of at least 300 ms, because the stop core's `WDOG=0` wait (`Disable-Drives`) happens inside the poll that serves it. That is a stop being carried out, not a stall.
- More than 65 536 gaps in one minute: p50, p99 and p99.9 are computed over the newest 65 536 (`kept`), and the largest gap stays exact. The minute closes at a tick, so `window_ms` can exceed 60 000 after a long handler, and the row says so.
- A stalled thread records nothing while it is stalled. The row appears at the first tick after. A stall that never ends leaves no row, so this measurement cannot show a hung server.
- About 1 440 rows a day while the server runs. The kind is stored, unlike `alive`, because the rows are the evidence for the lease numbers.
- **Nothing has been measured.** No row of this kind exists yet, and no lease or watchdog number can be derived from this entry. That needs the server running on the machine PC under Windows PowerShell 5.1 x86, through a real session of homing, runs and stops.

**What it does not change.**

- `vendor-udp` stays the default and its behaviour stays byte-identical: the same frames in the same order. No hash is pinned by this step.
- No gate closes. `docs/HEAD-PLC-GATE.json` stays NO-GO, G0 to G8 stay NOT PASSED, and fitting the PLC to the head stays **NO-GO**.
- `CLASSIFIER_VERSION` of the journal store stays 18. The new kind adds no rule and no cause, and the store registers a kind at every start.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs:156-161`) is unchanged. No `⚠` note in the code or the documents is rewritten or softened by this entry. The new comments at the touched stop-path places restate the standing residuals in the house style.
- The other half of S1, the vendor golden test (`scripts/test_vendor_udp_golden.ps1`, with `scripts/golden/README.md`), changes no program file and sends nothing: it loads the server's own functions and replays the vendor frames against recorders that send nothing. **Its golden file, `scripts/golden/vendor-udp-frames.txt`, is not committed by this step.** It is bootstrapped later from a CI log, as `scripts/golden/README.md` says. Until then the test prints one FAIL line by design, so the first CI run after this step is expected to show that test as failed. No hash is pinned.

**Residuals, as they stand after this entry (restated, not softened).**

- Unchanged: the E-stop is single-channel and needs a person, and nothing stops this machine automatically except software that may itself have failed; there is no external device monitoring (EDM) and no guard interlock; no controller or drive enforces a travel limit (the soft limits live only in the server); racking (Y1 against Y2) is undetected; the vendor boards acknowledge nothing; a Z height is a belief, not a measurement, because Z is open loop and a pulse count is a commanded position, not a measured one; `UnverifiedRotationFeedback` stays active.
- Open items carried unchanged: **the head leg of every software stop reaches no device today** (the vendor head board burned on 2026-10-29, and the head PLC is not fitted); the effect of `106r` on a Z lift is unproven, and `106r` still goes to the gantry board; a stop must reach three controllers over three links, only the E-stop is known to reach all three, and `smt-contract`'s arm gate and admission check are per command, not per link.
- Residuals 9 to 13 of `docs/HEAD-BACKEND.md` are not touched and none is closed by this entry. In particular this entry settles no lease value and no watchdog value: decision 4 of §12 (the lease and watchdog numbers) stays open, and its own recommendation waits for two weeks of rows.

**Not run, not fitted.** Nothing was run against any machine. No packet was sent to any machine address and no hardware was powered, connected or measured. The machine this was written on has no PowerShell, so `scripts/test_main_gap.ps1` and `scripts/test_vendor_udp_golden.ps1` were not run when they were written. They run in CI (pwsh 7) and on the machine PC under the 32-bit Windows PowerShell 5.1 when `scripts/run_ps_tests.ps1` is run there. The percentile rule was re-checked in Python against every expected value the measurement test uses. The golden test reports one FAIL until its golden file is committed from a CI log (an open item). `scripts/test_journal_store.py` has one check that fails on the branch before this step too: "every refusal message classifies to a cause other than refusal_other", on the message at `webui-server.ps1` that commit 04ad433 added ("A STOP arrived during the raise of nozzle"). This step changes no classifier rule and does not fix that check; it is recorded here, not hidden. The PLC is in its box.

**Written with this entry (same branch, same day), in this order.** This entry; then `docs/JOURNAL.md` (the new kind's two table rows and a decisions note), `docs/HEAD-BACKEND.md` (one status line in §7.2 and one in §9.2); then `webui-server.ps1` (the state, `Note-MainAlive`, `Write-MainGapRow`, three guarded calls and the row block at the end of the tick) and `journal_store.py` (the kind); then `scripts/test_main_gap.ps1` (new), `scripts/test_vendor_udp_golden.ps1` (new), `scripts/golden/README.md` (new), `scripts/test_supervision.ps1` (`Note-MainAlive` added to its list of stop-path functions that must not call the tick or its steps, `Write-MainGapRow` to its list of tick steps, and both to its list of comment blocks that must restate the residuals) and `scripts/test_journal_store.py` (two checks). The first commit of the step holds this entry and the two design and journal documents; the second holds the code, the tests and the golden README. No statement is reworded and no `⚠` line is touched.

## 2026-11-03 (software, nothing fitted) - step S2: mock_plc_serve with injections, and the Python test runner

**What this is.** Step S2 of `docs/HEAD-BACKEND.md` (§9.1, §9.3, §10) adds a test instrument for the head PLC's host code, and the runner that runs its Python tests. It adds three files and changes no existing program file:

- `head-plc/host/mock_plc_serve.py` (new). It serves the existing `mock_plc.MockPlc` on `127.0.0.1` over TCP, on a port the operating system chooses, and prints `MOCK READY port=<n>`. It exits when its standard input reaches end of file. It takes `--inject` options, listed below. It is a subclass that overrides a few methods. `head-plc/host/mock_plc.py` is not edited, because another team is editing that file.
- `head-plc/host/test_head_mock_serve.py` (new). Tests of each injection: in process on a fake clock, and over loopback for the process, the port, and the lower bound on the timing of the injections.
- `scripts/test_head_plc_python.ps1` (new). It runs `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py" -v` from the repository root. It fails when unittest exits non-zero, when fewer than one test runs, when any test is skipped, and when no Python 3.8 or later is found. A Python that cannot be found is a failure, never a skip. It looks for `python3`, then `python`, then `C:\Python314\python.exe`, as the other tests that call Python do, and uses the first one that runs.

**The injections, as implemented.** §9.1 names each one. Where that section leaves the meaning open, this entry fixes it.

- `drop_after=N` (N of 0 or more): on each connection the first N requests are answered. The next request is dropped before it is applied, and its connection is closed. The cut lands before the apply, not after, so a write that would have changed the PLC does not.
- `delay_ms=N`: every request is served N ms after it arrives, measured on the clock the mock runs on.
- `no_stop_latch`: a STOP_REQ is consumed and counted in STOP_REQ_COUNT, and nothing else happens: no latch, no step of STOP_EPOCH, no axis abort. The other stop causes (watchdog, fault, STOP_CMD) are unchanged, and a test shows that the watchdog still latches with this injection on.
- `wrong_layout`: LAYOUT_ID reads 406, not the 405 that `regmap.json` gives. The change is made to a copy in memory. The file is not changed.
- `run_on_ms=N` (N of 1 or more): selects `body="guess_ms"` and `guess_decel_on_abort=True`, as §9.1 says. The mock's own run-on model cannot honour a duration: its window follows from the move's acceleration. So this step fixes the hardware busy window after an abort at exactly N ms, and sets the train's deceleration so that the train stops at the end of that window. A move on the same axis inside the window is refused with reason 4 (BUSY), as the mock's model already does. With no injection nothing runs on after an abort. Which of these the real board does is UNKNOWN until T8 and T15.
- `max_connections=K` (K of 1 or more): the mock's own limit. A connection beyond K is accepted and closed at once.
- `cfg_fault=drop_before_apply`, `cfg_fault=drop_after_apply` or `cfg_fault=tear:K` (K from 1 to 13): one shot, on the first write that touches D144, the start of the 14-word configuration block D144 to D157. `tear:K` applies the first K words and closes the connection. The address is read from `regmap.json` (CFG_VALVE_POLICY) and checked against CFG_CHECK, which must sit 14 words after it, rather than typed in.

An unknown name, a value where none is allowed, a missing value, zero where a count must be positive, a repeated name, and `--host` are all refused with exit status 2. `--host` is not an option at all: the server binds loopback and has no way to bind anything else.

**What it is not.**

- It is not a model of the head board. The statement in the `mock_plc.py` docstring applies unchanged: a green test here proves that the host code matches this model of the contract, never that the board behaves like it. Each injection describes a failure a test needs to see. None is a fault the head PLC is known to have.
- It is not a safety function, and it adds none. Nothing in the server, the sidecar or the stop path reads it. Its tests check the mock and the host code against the mock, not the stop path on the machine.
- It is not a measurement. The timing checks assert a lower bound (a delayed request is not answered early) and never an absolute time.

**What it does not change.**

- `vendor-udp` stays the default, and its frames stay byte-identical. No PowerShell file of the server, the cycle or the launcher changes, and no existing test changes.
- Nothing is sent to any machine address. The server binds `127.0.0.1` only, and `MockPlc.serve()` refuses every other host, as it did before this step. The Python tests open a socket only to that loopback address.
- Nothing is written to any PLC, no motion is commanded, nothing is powered, and nothing is run against hardware.
- No gate passes. `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO.
- No decision is taken. Decision 15 stays as recorded (option A). Decisions 16 and 17 are not decided, and this step needs neither. Decision 7 of §12 (writing STOP_REQ on a mismatched layout) is not decided either: `wrong_layout` is an instrument for testing the host's refusal and is not a choice about that decision.
- No journal kind is added, so `docs/JOURNAL.md` is unchanged. `docs/HEAD-PLC.md` and `head-plc/INTERFACE.md` are unchanged, because neither states anything about the mock server or the Python runner.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs`) is unchanged.

**Residuals, as they stand after this entry (restated, not softened).** The standing residuals of `docs/HEAD-BACKEND.md` are carried unchanged:

- ⚠ The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may itself have failed.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit, and Y1/Y2 racking is undetected.
- ⚠ The vendor boards acknowledge nothing: "sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven.
- ⚠ Nothing models a stop accepted by two of three controllers.
- ⚠ The head leg of every software stop reaches no device today: the vendor head board burned on 2026-10-29, and the head PLC is not fitted.
- ⚠ The PLC's Z and R positions are commanded counts, not measurements, and whether a train runs on after an abort is UNKNOWN until T8 and T15. `run_on_ms` lets the host be tested against one answer. It measures nothing.
- ⚠ The PLC's interlocks are not a safety function.
- ⚠ Under `plc`, no home sensor confirms a nozzle's top.
- ⚠ `UnverifiedRotationFeedback` stays active.
- ⚠ The hold-or-drop decision and the stop and E-stop arrangement for the head remain open owner decisions.

Residuals 9 to 13 of `docs/HEAD-BACKEND.md` are not touched, and none is closed by this entry.

**Not run, not fitted.** Nothing was run against any machine, and nothing was fitted. No PowerShell is installed where this was written, so `scripts/test_head_plc_python.ps1` is checked by reading only and is not claimed to pass; it runs in CI and on the machine PC. The Python tests are run after their code is written, and the result is reported with the step, not claimed here.

**Written with this entry (same branch, same day), in this order.** This entry, then `docs/HEAD-BACKEND.md` (one status line added to §9.1 and one to §9.3, after the existing text, which is not changed). The first commit of the step holds those two documents. The second commit holds the three new files named above and nothing else. No statement is reworded and no `⚠` line is touched.

## 2026-11-03 (software, nothing fitted) - step S3: headplc.ps1 skeleton, backend resolution, the gate and modes, the evidence latch

**What this is.** Step S3 of `docs/HEAD-BACKEND.md` (§10, the S3 row, and §1, §3.1, §9.3) adds the host side of backend selection. It is written so that `vendor-udp`, the default and the only backend a machine without `head-backend.json` can have, runs as it did before. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion or powers anything. The step adds:

- `headplc.ps1` (new, at the repo root, dot-sourced by `webui-server.ps1` beside `cycle.ps1`). It holds `Resolve-HeadBackend`, which reads `head-backend.json` and the gate file `docs/HEAD-PLC-GATE.json`, checks both, and returns one of `vendor-udp`, `plc-sim`, `plc-bench`, `plc-t13` or `refused`; the gate's validation and its GO check, which recomputes the SHA-256 of the body between the two gate markers and honours a GO only when it equals `residuals_sha256`; the T13 window check (at most 120 minutes, containing the current UTC time); the literal-address rules, which refuse the ZMC, gantry and head /24s derived from `$ZmcIp`, `$GantryIp` and `$HeadIp`; the machine-evidence test (`$controllerConnected` unless `$script:zmcSimulated` is set, a local NIC on a refused /24 other than loopback, and a gantry board report unless `$script:zmcSimulated` is set); a C# 5 `SmtHeadPlc.V1.NetWatch`, which only sets a flag when `NetworkChange.NetworkAddressChanged` fires, so that no PowerShell delegate runs on a thread-pool thread; the latch, which in `plc-sim` and `plc-bench` calls `Enter-SafeState` with cause `head_backend_evidence` and then latches `refused`, and in `plc-t13` latches `refused` with cause `head_backend_t13_expired` once `t13_window.to` has passed; and two refusal stubs, `Submit-HeadPlcOp` and `Get-HeadArmRefusal`, which answer `head_backend_refused` because no PLC site is wired yet.
- `webui-server.ps1`:
  - `headplc.ps1` is dot-sourced behind `Test-Path`, beside `cycle.ps1`.
  - Backend resolution runs once, straight after `$stateFile`, before the first `Try-ConnectZmc`.
  - `Try-ConnectZmc` returns `$false` as its first statement, before any ping or ZMC call, under `plc-sim` and `plc-bench`, and records `ZMC connection refused: head backend <mode> forbids a machine`. That covers its four callers.
  - `Send-Head-Udp` returns `$false` before it opens a socket when the backend is not `vendor-udp`, and sets `$script:headUdpError`.
  - `$stopSync` carries `headBackend` into the door's runspace, and the door's preamble reads it.
  - When the backend is not `vendor-udp`, `Invoke-SentinelDoor` records one `not_applicable` entry (`Add-SentinelNotApplicable`) in place of its two head frames. That entry is not counted, and `Invoke-SoftwareStop` files it under `frames_not_applicable`, never under `frames_sent` or `frames_not_sent`. Under `vendor-udp` no entry carries the flag and the record is unchanged.
  - `Invoke-Arm` refuses before it releases any halt when the backend is not `vendor-udp`, with `head_backend_refused: head PLC not wired`. It does not set `armed`.
  - `Update-BoardReports` calls `Invoke-HeadEvidenceCheck` under `plc-sim`, `plc-bench` and `plc-t13`, inside a try that fails closed (a throw latches `refused`).
- `scripts/sim/machine_sim.ps1` sets `$script:zmcSimulated = $true` beside its `$script:controllerConnected = $true`. No other file sets it.
- `.gitignore` gains `/head-backend.json`, and `head-backend.example.json` is committed at the repo root with `vendor-udp`.
- Tests: `scripts/test_head_backend_resolve.ps1` is extended, `scripts/test_head_plc_translate.ps1` is new and covers the Send-Head-Udp guard only, and `scripts/test_head_backend_isolation.ps1` is new and is a static scan only.

**What it does not change.**

- `vendor-udp` stays the default. Its frames and their order do not change: each new call from existing code sits behind the inline backend test, and the door's `not_applicable` entry and the `frames_not_applicable` line are reached only when the backend is not `vendor-udp`.
- No gate moves. `docs/HEAD-PLC-GATE.json` stays NO-GO with every gate open, and nothing is written between the gate markers of this file.
- Decision 15 is DECIDED (option A), as its own entry records, and this step does not change that. Decisions 16 and 17 are NOT decided. S3 needs neither. Where S3's code depends on them, it is labelled "pending decision 16" or "pending decision 17" in the code.
- ⚠ **Pending decision 16.** Under `plc-sim` and `plc-bench` a software stop reaches no head device and no PLC in this step: the head frames are recorded as `not_applicable`, and the stop leg (the C# `Fire()` of S5 and S6) does not exist yet. The record now says "not applicable", not "not sent". It does not say that anything was stopped, and it must not be read as a stop. The head board already reaches no device, and that is unchanged.
- No journal kind and no cause are added. `docs/JOURNAL.md` and `journal_store.py` are unchanged. The latch passes `head_backend_evidence` and `head_backend_t13_expired` to `Enter-SafeState`, as the design states them, and `journal_store.py` `CAUSES` does not classify them yet. Registering them changes the classifier version, so it belongs with the journal change (open below).
- Nothing is sent to the PLC, not even to the mock. No file under `head-plc/` changes, and the Python tests of `head-plc/host` are not changed by this step.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs`) is unchanged, and no safety function is added.

**What is not done in this step (open, with the reason).**

1. `scripts/test_head_plc_door.ps1` (real loopback receivers under plc) is not written.
2. The third replay mode of `scripts/test_vendor_udp_golden.ps1` is not added. The golden file is still not committed.
3. The header chip, `/api/status.head_backend`, `/api/machine.head_backend`, the startup console line and the page are not done.
4. The journal kind `head.backend` and the causes `head_backend_evidence` and `head_backend_t13_expired` are not registered in `journal_store.py` or `docs/JOURNAL.md`.
5. `Submit-HeadPlcOp` is the only PLC refusal. The twelve call sites and their early PLC branches are step S9.
6. The Reset route's checks after Invoke-Arm are step S11. Until then a refused arm under `plc` can still reach the Reset route's usual text. The Persian refusal text for `refused` is step S13.
7. `scripts/test_head_backend_isolation.ps1` is a static scan of the names this step adds. It is not the test of §9.3 that loads `webui-server.ps1` alone with `headplc.ps1` absent.
8. The §9.3 checks that need a running server (the four Try-ConnectZmc callers in a live run, the resolution order at run time) are checked by static text only.
9. `scripts/test_head_plc_translate.ps1` checks only the Send-Head-Udp guard. The rest of its row is step S9.

**Residuals, as they stand after this entry (restated, not softened).** The standing residuals of `docs/HEAD-BACKEND.md` and of this file are carried unchanged:

- ⚠ The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may itself have failed.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit, and Y1/Y2 racking is undetected.
- ⚠ The vendor boards acknowledge nothing: "sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven.
- ⚠ Nothing models a stop accepted by two of three controllers.
- ⚠ The head leg of every software stop reaches no device today: the vendor head board burned on 2026-10-29, and the head PLC is not fitted. Under `plc-sim` and `plc-bench` it is recorded as not applicable (pending decision 16).
- ⚠ The PLC's Z and R positions are commanded counts, not measurements. Whether a train runs on after an abort is UNKNOWN until T8 and T15.
- ⚠ The PLC's interlocks are not a safety function. Under `plc`, no home sensor confirms a nozzle's top.
- ⚠ `UnverifiedRotationFeedback` stays active.
- ⚠ The hold-or-drop decision and the stop and E-stop arrangement for the head remain open owner decisions (decisions 1 and 16).
- ⚠ The machine-evidence latch is a proxy. It notices a ZMC, a NIC on the machine's /24s or a gantry report, and it notices nothing else. An E-stop press is still recorded nowhere.

**Not run, not fitted.** Nothing was run against any machine, and nothing was fitted. No PowerShell is installed where this was written, so every .ps1 this step adds or changes is checked by reading only. `scripts/test_head_backend_resolve.ps1`, `scripts/test_head_plc_translate.ps1` and `scripts/test_head_backend_isolation.ps1` are not claimed to pass. They run in CI (pwsh 7) and on the machine PC under Windows PowerShell 5.1 through `scripts/run_ps_tests.ps1`. The Python tests of `head-plc/host` were run, and their result is reported with the step.

**Written with this entry (same branch, same day), in this order.** This entry; then `docs/HEAD-BACKEND.md`, which gets one status note at the end of §1.2, §1.4, §1.5, §3.1, §9.2 and §9.3 and one after the paragraph below the §10 table. No existing statement is reworded or deleted, and no `⚠` line is touched. `docs/HEAD-PLC.md`, `head-plc/INTERFACE.md` and `docs/JOURNAL.md` are unchanged, because S3 changes no PLC contract, no ladder and no journal kind. The first commit of the step holds this entry and the design document. The second holds the code and the tests.

## 2026-11-03 (software, nothing fitted) - step S3b: the header chip, the golden's third replay, the door test and the journal causes

**What this is.** Step S3b of `docs/HEAD-BACKEND.md`. It finishes the open items of step S3 that the step brief gives it, and it records which items of the S3 entry above stay open. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion or powers anything. The step adds:

- **The header chip, with plain labels** (`docs/HEAD-BACKEND.md` §1.6, §9.3). `/api/status` carries `head_backend`, a block with one field, `backend`: the name the resolver gave (`vendor-udp`, `plc-sim`, `plc-bench`, `plc-t13` or `refused`). The page's header shows `Head:` and that name, or `unknown` until the first status arrives. It shows nothing else: no reason, no window, no colour. The richer labels of §1.6 are not written in this step.
- **`Get-HeadBackendStatus`** in `headplc.ps1`, which returns that one field. The `/api/status` call is guarded by `${function:}` and try/catch, and a failure reports `refused`.
- **The journal causes.** `journal_store.py` `CAUSES` registers `head_backend_evidence` and `head_backend_t13_expired` (kind `safe_state`, severity `stop`) and `head_backend_refused` (kind `refusal`, severity `warning`), with the rules that name their texts. `CLASSIFIER_VERSION` goes from 18 to 19, which `docs/HEAD-BACKEND.md` §8.4 gives for the head backend's refusal rules. A database stored under 18 is re-classified at its next start, because `safe_state` and `refusal` are in `RECLASSIFIED_KINDS`. The pin in `scripts/test_journal_store.py` moves with it, with its reason beside it.
- **The golden's third replay** (`docs/HEAD-BACKEND.md` §9.2). `scripts/test_vendor_udp_golden.ps1` loads `headplc.ps1` at script scope and replays the vendor scenarios with `$script:headBackend` set to `plc-sim`, then to `refused`. For those two replays its head stand-in calls `Invoke-RealHeadSend`: the server's own `Send-Head-Udp` text, taken from `webui-server.ps1` by its syntax tree and renamed, not a hand copy, so the server's guard is what runs. No head frame may be recorded under either, and every head send must be refused. The second check is the one that can fail: the frame recorder is reached only on the stand-in's vendor branch, so "no head frame" alone would pass with the guard removed. [Corrected in the docs commit after 0c2da86: the earlier wording said the stand-in called the server's own function and did not say it is the renamed text. The return-value check was added in this step, and a mutation test in a scratch copy showed that it fails when the guard is removed.] The two existing replays are unchanged. The golden file is still **not** committed.
- **`scripts/test_head_plc_door.ps1`** (`docs/HEAD-BACKEND.md` §9.3, the part of its row that step S3 can meet). The second stop door's functions run in process against loopback boards. Under `plc-sim` and under `refused` the head board receives no datagram; the gantry board receives the feeder cancels, `101n`, `102n` and `106r` in that order; the door's frame count excludes the head frames; and the one head entry is recorded as not applicable, never as sent. A control run under `vendor-udp` shows the two head frames the door sends in that backend. The static part checks that `Invoke-SoftwareStop` files a not-applicable entry under `frames_not_applicable` and in neither `frames_sent` nor `frames_not_sent`. ⚠ The checks that the nudge datagram precedes the STOP_REQ bytes and that Fire runs before `$s.lock` belong to steps S5 and S6, which decision 16 governs. They are not in this file and are not claimed.
- **Checked, unchanged.** `.gitignore` carries `/head-backend.json`, and `head-backend.example.json` is at the repo root and parses as JSON (both added in S3).

**What it does not change.**

- `vendor-udp` stays the default. Its frames and their order do not change: the new status call and the new journal causes add no frame, and the golden's two existing replays are not edited.
- No gate moves. `docs/HEAD-PLC-GATE.json` is not touched and the verdict stays NO-GO with every gate open. Nothing is written between the gate markers of this file.
- No PLC contract changes. `docs/HEAD-PLC.md` and `head-plc/INTERFACE.md` are not amended by this step, because nothing in it changes a PLC contract, a ladder or a register.
- Decision 15 stays DECIDED (option A), as its own entry records. **Decisions 16 and 17 are NOT decided.** Where a line of this step depends on decision 16 it says "pending decision 16". Decision 17 is not used.
- Under `plc-sim` and `plc-bench` a software stop still reaches no head device. Its head entry is recorded as not applicable (pending decision 16), and the record never says that it was sent. The head board already reaches no device, and that is unchanged.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs`) is unchanged, and no safety function is added.

**What is not done in this step (open, with the reason).**

1. The journal kind `head.backend` is **not registered and not emitted**. The startup row and the T13 expiry row of `docs/HEAD-BACKEND.md` §1.4 and §1.6 are not written. The latch's own `safe_state` row carries the evidence or the window in its reason text and in its cause, which the classifier now reads. The kind is a later step's change, with its own rows.
2. `/api/machine.head_backend`, the startup console line, the Persian chip labels and the colours of §1.6: S13 and later. The chip shows the name only, as this step's brief requires; §1.6's table is not met in S3b.
3. The PLC refusal at each of the twelve call sites, and the callers of `Submit-HeadPlcOp`: S9.
4. The Reset route's check on `$script:armRefusal` (S11), and the Persian refusal text (S13). The arm route still answers "Arm did not take." with the text `$machineState.last` holds afterwards, and `Sync-Hardware-State` may replace it. The `head_backend_refused` text therefore reaches the operator only when a later step sends it.
5. The isolation test of §9.3 that loads `webui-server.ps1` alone with `headplc.ps1` absent. `scripts/test_head_backend_isolation.ps1` remains the static scan, with its count of headplc calls kept current.
6. The golden file `scripts/golden/vendor-udp-frames.txt` is not committed.
7. The Fire and nudge checks of `test_head_plc_door.ps1` (S5 and S6), and the rest of `test_head_plc_translate.ps1` (S9).
8. ~~Nothing here has been run. No PowerShell is installed where this was written, so every `.ps1` this step adds or changes is checked by reading only. The PowerShell tests run in CI (pwsh 7) and on the machine PC under Windows PowerShell 5.1 through `scripts/run_ps_tests.ps1`. Their results are not claimed.~~ [Corrected in the docs commit after 0c2da86: the tests were run here, under PowerShell 7.4.14 on Linux (the Microsoft package, unpacked into the scratch area and not installed system-wide), with the results in the section below. Not run: Windows PowerShell 5.1 on the machine PC, and CI, which has not been awaited. No result is claimed for either.]
9. `scripts/test_journal_store.py` has one failure, `every refusal message classifies to a cause other than refusal_other [1]`. It fails on the tree before this step's code commit as well. It is reported with this step and not fixed in it. ~~It came from commit 04ad433.~~ [Withdrawn in the docs commit after 0c2da86: that attribution was never checked. The check's text was added by 3deaf3e, and which commit first made it fail was not bisected.]

**Residuals, as they stand after this entry (restated, not softened).** The residuals of the S3 entry above are carried unchanged:

- ⚠ The E-stop is single-channel and needs a person. Nothing stops this machine automatically except software that may itself have failed.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit, and Y1/Y2 racking is undetected.
- ⚠ The vendor boards acknowledge nothing: "sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven.
- ⚠ Nothing models a stop accepted by two of three controllers.
- ⚠ The head leg of every software stop reaches no device today: the vendor head board burned on 2026-10-29, and the head PLC is not fitted. Under `plc-sim` and `plc-bench` it is recorded as not applicable (pending decision 16).
- ⚠ The PLC's Z and R positions are commanded counts, not measurements. Whether a train runs on after an abort is UNKNOWN until T8 and T15.
- ⚠ The PLC's interlocks are not a safety function. Under `plc`, no home sensor confirms a nozzle's top.
- ⚠ `UnverifiedRotationFeedback` stays active.
- ⚠ The hold-or-drop decision and the stop and E-stop arrangement for the head remain open owner decisions (decisions 1 and 16).
- ⚠ The machine-evidence latch is a proxy. It notices a ZMC, a NIC on the machine's /24s or a gantry report, and it notices nothing else. An E-stop press is still recorded nowhere.
- ⚠ The chip shows the backend the resolver chose. It does not show that anything is connected, that any PLC answers, or that a stop reaches a device. A `refused` chip is not a safe state by itself.

**Not run, not fitted.** Nothing was run against any machine, and nothing was fitted. Nothing was sent to any address, and no file under `head-plc/` changed. The Python tests of `journal_store.py` were run, and their result is reported with the step.

**Run, and what it found (the docs commit after 0c2da86).** What ran, and where: PowerShell 7.4.14 on Linux (the Microsoft package, unpacked into the scratch area; not CI, and not Windows PowerShell 5.1), `/opt/node22/bin/node` for the page tests, and `python3 -I` for the journal test. The verdicts are for the code tree that the code commit records.

- `scripts/test_head_plc_translate.ps1`: 28 checks ok, 0 failures.
- `scripts/test_head_backend_isolation.ps1`: 27 checks ok, 0 failures.
- `scripts/test_head_backend_resolve.ps1`: 185 PASS, 0 FAIL, including the chip checks of its section (10).
- `scripts/test_head_plc_door.ps1` (new): 17 of 17 pass, in about three seconds. Checked by mutation: with the PLC branch removed from a scratch copy of the door, 6 checks fail.
- `scripts/test_vendor_udp_golden.ps1`: 12 PASS, 1 FAIL. The FAIL is the missing golden file, which no commit has ever contained; the test was added by 7fb20ca (step S1). Checked by mutation: with the guard returning true in a scratch copy, both new return-value checks fail (54 of 54 head sends accepted).
- `scripts/test_cycle_data.ps1`: 208 checks, 0 failures.
- `scripts/test_journal_store.py`: 378 PASS, 1 FAIL, the failure of item 9. Before this step's code it was 367 PASS with the same 1 FAIL.
- `scripts/run_ps_tests.ps1 -Node /opt/node22/bin/node -TimeoutSec 280`: 57 passed, 1 failed, 0 not run. The failure is `test_vendor_udp_golden.ps1`, for the reason above. All nine page tests pass.
- `head-backend.example.json` parses as JSON. `.gitignore` carries `/head-backend.json`. `git diff --check` is clean, and `headplc.ps1` is ASCII after its BOM.

**The three CI failures, and their causes (found by running the tests, not by reading them).** Under pwsh 7 the three tests named in the step brief failed before this step's changes.

1. `Body.Statements` is null for a function under pwsh 7, so an index into it fails. This hit the translate test's check (1), the isolation test's (4) and the resolve test's (7). The fix is a `Get-FnStatements` helper that reads `Body.EndBlock.Statements` when `Body.Statements` is null. The expectations are unchanged.
2. `IfStatementAst` has no `ElseCase` property; its else branch is `ElseClause`. This hit the isolation test's (5). The fix is the property name. The expectation is unchanged.
3. A product bug in `headplc.ps1`: `@(Get-HeadPropertyValue $gate 'bench_sessions')` wraps the whole list as one item, because the function returns `,$p.Value`. No `plc-bench` session was ever found, so the backend was refused. That fails closed. It is fixed by keeping the list in a variable first. The return rule is the same in Windows PowerShell 5.1, which has not been run.
4. A product bug in `headplc.ps1`: pwsh 7's `ConvertFrom-Json` types an ISO 8601 text ending in `Z` as a `DateTime` of kind Utc, so `Read-HeadUtcText` refused a valid T13 window under pwsh 7. That fails closed. It is fixed by a `DateTime` branch that accepts kind Utc with whole seconds. The text branch, which is what 5.1 returns, is unchanged. The shells still differ on a lower-case `z` and on a zero fraction: pwsh 7 accepts those and 5.1 refuses them, so on the machine such a window is refused. That is fail-closed and is recorded in the code comment.

**Test expectations changed, and why.**

- `test_head_backend_isolation.ps1` (2): the set of headplc functions that `webui-server.ps1` calls goes from four to five, with `Get-HeadBackendStatus`, the status block's one call (§1.6). The list is kept current, as §9.3 asks. This is a new call, not a loosened check.
- The `CLASSIFIER_VERSION` pins in `test_journal_store.py` and `test_cycle_data.ps1`: 18 becomes 19, for the new refusal rule and the two causes (§8.4).
- `test_vendor_udp_golden.ps1`: the third replay is new and gains two checks. The two existing replays and their checks are unchanged.
- `test_journal_store.py`: 11 new checks in this step. Its two new range literals are written as `\u` escapes, which changes no check.
- Every other edit to the three named tests is an access fix (items 1 and 2 above), not an expectation change.

**Open items found by this run.**

- ⚠ `Invoke-SoftwareStop` still writes the operator's status line as "stop frames to the vendor boards (106r head; 101n, 102n, 106r gantry)" under a PLC backend, while the journal records the head entry as not applicable. The line does not say so. It is not changed here, because the wording of an operator line is outside this step's brief; it belongs with S9 or S13. The journal entry is the record, and the status line overstates the head leg.
- The golden file `scripts/golden/vendor-udp-frames.txt` has never been committed, so `test_vendor_udp_golden.ps1` fails on a clean checkout, and has done so since S1 (7fb20ca). It is a capture of what this server sends, and it has to be read against the scenarios in that test's header. This step does not write it. The step brief did not list this test among the three to fix.
- Windows PowerShell 5.1 on the machine PC has not run these tests. CI has not been awaited.
- Commit order: the entry above names two commits, but the step has three: 0c2da86 (this entry, the design notes and the journal section), then the docs commit that carries this correction, then the code commit.

**Written with this entry (same branch, same day), in this order.** The first commit holds this entry, the status notes in `docs/HEAD-BACKEND.md` (§1.2, §1.4, §1.5, §1.6, §8.4, §9.2, §9.3 and §10, each a new paragraph after the existing text, with no existing statement reworded or deleted), and a decision section in `docs/JOURNAL.md`. No `⚠` line of any document was touched. The second commit holds the code, the tests and the journal's table rows.

## 2026-11-03 (software, nothing fitted) - step S4: the per-leg stop outcome on the vendor path

**What this is.** Step S4 of `docs/HEAD-BACKEND.md` section 10, whose row is the one that names the step, and section 6 of that document, which it implements for the vendor path. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion or powers anything. The step's tests run against recorders and loopback sockets. It adds, on the vendor path:

- **`New-StopLegs`** (`webui-server.ps1`) returns one outcome per controller, read from the stop core's record: `zmc`, `gantry`, `head`, `acknowledged` (out of 3) and `backend` (`docs/HEAD-BACKEND.md` section 6.1). A leg is `ACKNOWLEDGED`, `SENT NOT CONFIRMED` or `NOT SENT`. The gantry leg is never `ACKNOWLEDGED`, and neither is the vendor head leg, because those boards acknowledge nothing. The ZMC leg is `ACKNOWLEDGED` only when `RAPIDSTOP(2)` and `WDOG=0` both returned 0. That shows the ZMC executed two commands, not that an axis stopped. On `vendor-udp` the most a stop can acknowledge is 1 of 3.
- **The ZMC's return codes are captured.** `Send-StopRapid` and `Disable-Drives` keep the code `Zmc-Exec` leaves in `$script:zmcLastRc` for each call they make: in the stop's record, and in that call's frame entry as `rc`. A call that did not reach the controller records no code, and a call that was never made is not recorded at all.
- **`/api/status.stop_legs`** carries the last stop's legs, or null until a stop has been taken since the server started.
- **The journal.** `safe_state.data.legs` carries the legs. A new kind, `stop.legs`, is written once per software stop, after its `safe_state`, with the cause and the legs. It is registered with severity `info`, not `stop`, because the `v_stop` view counts every `stop`-severity row as a stop and this row describes a stop already recorded.
- **The server console** prints one line per stop: `STOP legs: ZMC ACK, gantry SENT-NC, head SENT-NC (1/3)`.
- **The second stop door's 202 answer** gains a `legs:` line describing the door's own frames. The door sends no ZMC command, so its ZMC leg reads `NOT SENT`; the server carries the stop out and records the ZMC leg itself.
- **The page** shows a stop banner (`#stopLegsBar`) with one Persian row per controller, the count, the clause that the 106r effect is not proven, and the E-stop sentence word for word. The Reset confirmation names the last stop's legs before its question.
- **The launcher's `launcher.session_end`** gains `stop_legs`, read from `/api/status` after the disarm POST and before the server is stopped, with a 3 s timeout. A read that fails records null.

**What the step does not change.**

- `vendor-udp` stays the default. **Its frames and their order do not change:** no datagram is added, removed or reordered. `Invoke-SoftwareStop`'s English `machine.last` text is unchanged, and its test pins it. The status poll sends no command to any controller, and its test pins that too.
- Under a PLC backend the head leg is reported `NOT SENT`, with the reason that the head PLC stop leg is not wired yet. That is the truth at this step: steps S5 and S6 wire the leg, and nothing reaches the PLC here. The code that says so is labelled **pending decision 16** (`docs/HEAD-BACKEND.md` section 12, item 16). Decision 16 is not decided by this entry. Decision 17 is not used. Decision 15 stays DECIDED (option A).
- No gate moves. `docs/HEAD-PLC-GATE.json` is not touched, the verdict stays NO-GO, and nothing is written between the gate markers of this file.
- No PLC contract, ladder or register changes, so `docs/HEAD-PLC.md` and `head-plc/INTERFACE.md` are not amended by this step. `docs/JOURNAL.md` gains the `stop.legs` row and `docs/HEAD-BACKEND.md` gains status notes in sections 6.4, 8.4, 9.3 and 10. No existing statement in them is reworded or deleted; the superseded sentence in the section 10 status for step S3 ("S4 has not started.") is marked in place.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs`) is unchanged, and no safety function is added.

**Residual 8, as it stands after this step.**

- ⚠ Nothing models a stop accepted by two of three controllers. Step S4 closes that gap **in code for the vendor path only**: the model now carries one outcome per controller, and the most a vendor stop can acknowledge is the ZMC leg (1 of 3). It does not close the gap physically. A ZMC leg `ACKNOWLEDGED` means the ZMC returned 0 for `RAPIDSTOP(2)` and for `WDOG=0`. It is not a measurement that anything stopped. The gantry board and the vendor head board acknowledge nothing, so their legs are `SENT NOT CONFIRMED` at most. The head PLC leg belongs to steps S5 and S6.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server.
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ The E-stop is the only stop known to reach all three controllers. The head leg of a software stop still reaches no device under a PLC backend until steps S5 and S6 land and the gate passes.
- Residuals 9 to 13 of `docs/HEAD-BACKEND.md` (the PLC's counts, the PLC's interlocks, the axes refused under R8, the unconfirmed Z home, and the E-stop's effect on the head) are unchanged by this step, and this step does not close any of them.

**Checks the step is written to pass.** `scripts/test_stop_legs_vendor.ps1` (new): the legs of a vendor stop, the captured return codes, the frame order and content of a vendor stop (unchanged), the `safe_state` and `stop.legs` rows, the console line, `/api/status.stop_legs`, the door's 202 line, the journal kind, the page banner and the launcher's record, each against a defect it exists to catch. `scripts/test_safe_state_output.ps1` gains the new names it loads. `scripts/test_journal_store.py` is not changed. `head-plc/host`'s `unittest discover` is not changed.

**Not done in this step (open, with the reason).**

1. The head PLC leg (`Fire`, the keeper, the verdict, `plc` text built from the legs): steps S5 and S6. Until then a PLC-backend stop reports its head leg `NOT SENT`, and `stop.legs` under a PLC backend carries that.
2. The page banner and the Reset line are checked by reading and by the page's offline test. No browser has run them on the machine.
3. `scripts/test_journal_store.py` has one failing check, carried over from step S3b (item 9 of its entry): `A STOP arrived during the raise of nozzle 1, 1. The gantry did not move.` (`webui-server.ps1`) is not classified. Fixing it is a classifier change that moves `CLASSIFIER_VERSION`, which step S12 owns, so this step leaves it.
4. The launcher's `stop_legs` is read after the disarm. If the server does not answer within 3 s the record holds null, which means "not read", not "no stop".
5. PowerShell tests run in CI (pwsh 7) and on the machine PC under Windows PowerShell 5.1. No PowerShell test is claimed by this entry.
6. The golden file `scripts/golden/vendor-udp-frames.txt` is still not committed, so `scripts/test_vendor_udp_golden.ps1` still prints its one FAIL line.

**Commit order.** This entry and the design-document notes are the first commit, "SAFETY-RESIDUALS and design docs: step S4". The code and the tests are the second, "step S4: per-leg stop outcome on the vendor path".

## 2026-11-03 (software, nothing fitted) - step S5: the head PLC stop leg in C#, its keeper and the parity vectors

**What this is.** Step S5 of `docs/HEAD-BACKEND.md` section 10, whose row names the step, and sections 6.1 to 6.3 of that document, which it implements. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion or powers anything. Nothing calls the new code: the stop path reaches `Fire()` only in step S6. The step's tests run against loopback sockets, a loopback mock PLC and a loopback listener that never answers. It adds:

- **`$script:HeadPlcStopLegSource`** (`headplc.ps1`). A C# 5 source string that defines the static class `SmtHeadPlc.V1.HeadPlcStopLeg` and the type `SmtHeadPlc.V1.Reading`. The server compiles it with `Add-Type` when a later step needs it. The class holds connection #3 `stop` and nothing else.
- **`Fire(src)`.** Sends the loopback nudge `STOPPED src=<door|main|unknown> fire=<n>` first, then makes one non-blocking send of a pre-built STOP_REQ write on #3, and returns `SENT`, `COALESCED` or `NOT_SENT`. It never reads and never waits for a reply. When its 5 ms try on the send lock fails, the write is left to the keeper and the call returns `COALESCED`. A write that did not leave this PC is `NOT_SENT`, and that verdict is published at once.
- **The keeper.** One background thread (`IsBackground` is true), driven by `Step(nowMs)`. On each pass it reconnects #3 with a backoff from 500 ms to 2 s, sends a coalesced write, reads replies matched by MBAP transaction id, reads D100 once a second (three misses mark #3 down), and runs the readback of each fire: STATUS (D100, 24 words), then STOP_REQ (D141), every 20 ms for 150 ms from the first pass that sees the write. Its verdict is the rule of `plc_link._stop_readback`, and `HeadPlcStopLeg.Verdict` implements that rule.
- **Pending decision 16, the second write.** The keeper writes STOP_REQ a second time only when no reply to the first write has come within 50 ms of the first sight of the write (`ResendNoReplyMs`), and only once. The readback window is 150 ms, so a 250 ms wait could never change the verdict. This is the recommended option of decision 16 of `docs/HEAD-BACKEND.md` section 12, and the code labels it "pending decision 16". Decision 16 is not decided by this entry.
- **Parity vectors.** `head-plc/host/gen_stop_leg_vectors.py` drives `plc_link._stop_readback` over a set of readback scripts and writes `head-plc/host/stop_leg_vectors.txt`. The header of that file carries the SHA-256 of `plc_link.py`, read in its LF form. `python3 -I head-plc/host/gen_stop_leg_vectors.py --write` regenerates the file. A stale header fails the Python test and the PowerShell test, and each message names that command.
- **The C# source's own pin.** `scripts/test_head_plc_stop_leg.ps1` pins the SHA-256 of the C# source text. A change to the source changes that pin in the same commit.
- **Tests.** `scripts/test_head_plc_stop_leg.ps1` (new) and `head-plc/host/test_head_stop_leg_vectors.py` (new), listed under "Checks" below.

**What the step does not change.**

- `vendor-udp` stays the default. Its frames and their order do not change, and no vendor function is edited.
- Under a PLC backend the head leg of a software stop is still `NOT SENT`, and `Submit-HeadPlcOp` still refuses with `head_backend_refused`. No call site reaches `Fire()`, `Step()` or the keeper. Those are step S6.
- No ZMC, gantry board, vendor head board, sidecar, HL1 line or journal row is added. `docs/JOURNAL.md` is not changed, because the step writes no row.
- No gate moves. `docs/HEAD-PLC-GATE.json` is not touched, the verdict stays NO-GO, and nothing is written between the gate markers of this file.
- `head-plc/host/plc_link.py` and `head-plc/regmap.json` are not edited. The vectors are read from them.
- `SafetyResidual::AS_BUILT` and the `smt-contract` crate are unchanged. No safety function is added.
- Decision 16 is not decided, and decision 17 is not used. Decision 15 stays DECIDED (option A).

**Residual 8, as it stands after this step.**

- ⚠ Nothing models a stop accepted by two of three controllers in the running software. This step writes the head leg's code and connects it to nothing. The stop path still reports the head leg as `NOT SENT` under a PLC backend, so residual 8 is open at the call level, as it was after S4.
- An acknowledged head leg will mean that the PLC latched the stop and consumed STOP_REQ, and that its count moved. It will not be a measurement that anything stopped.

**Deviations from the design, each recorded in `docs/HEAD-BACKEND.md` section 6.3.**

1. The C# source is a here-string in `headplc.ps1`, beside the NIC watcher's source, and it is compiled as its own `Add-Type` unit. The NIC watcher's source and its tests are not touched.
2. The readback window starts at the first keeper pass that sees the write, at most 2 ms after `Fire()`, and not at the call. `Fire()` reads no clock.
3. The send lock is taken with `Monitor.TryEnter` and a timeout everywhere: 5 ms in `Fire()`, 2 ms in the keeper's sends, and 50 ms to close a socket. Nothing in the step waits on the lock. The read path never takes it.
4. The keeper reads replies by non-blocking polls on each pass, and the thread waits 2 ms between passes, woken by `Fire()`. There are no reply waits in 2 ms slices.
5. The stop leg has two test instruments, `TestHoldSendLock` and `Reset`. No production code calls them, and the test checks that by a text scan.
6. **The second write waits 50 ms, not 250 ms.** The status paragraph of section 6.3 and the first draft of this entry said 250 ms, which is the regmap's `ack_wait_timeout_ms` for host commands (section 2.5), a different wait. That 250 ms is longer than the 150 ms readback window, so a resend made after it could never change the verdict. The keeper resends at 50 ms from the first sight of the write, still only once and still pending decision 16. The value is the code's `ResendNoReplyMs`, and section 6.3 names it.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server.
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ The E-stop is the only stop known to reach all three controllers. The head leg of a software stop still reaches no device under a PLC backend, because this step does not connect it.
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated. Its interlocks are not a safety function.
- ⚠ A stop must reach three controllers over three links. The arm gate and the admission check are per command, not per link.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped (residual 11 of `docs/HEAD-BACKEND.md`).
- Residuals 9 to 13 of `docs/HEAD-BACKEND.md` (the PLC's counts, the PLC's interlocks, the axes refused under R8, the unconfirmed Z home, and the E-stop's effect on the head) are unchanged by this step, and this step closes none of them.

**Checks the step is written to pass.**

- `scripts/test_head_plc_stop_leg.ps1` (new). The source checks: no C# 6 feature, the pin, no blocking lock anywhere, the send lock used only through timed tries, the nudge sent before the write, the keeper thread a background thread, and the period, window and gap constants. The compile by `Add-Type`. The parity: the header hash of `plc_link.py`, the STOP_LATCHED bit, the window and the gap, and each vector's verdict and count replayed through `Verdict`. Against `head-plc/host/mock_plc_serve.py` on 127.0.0.1: the connection, a `SENT` that returns before any reply, an `ACKNOWLEDGED` verdict, the nudge datagram, a contended send that is `COALESCED` and goes out once after the lock is freed, `SENT NOT CONFIRMED` under `no_stop_latch`, and the background keeper's verdict. Against a loopback listener that never answers, under a fake clock: no verdict inside the window, exactly one resend and no second, a window that closes with `SENT NOT CONFIRMED`, and three missed D100 reads that mark #3 down.
- `head-plc/host/test_head_stop_leg_vectors.py` (new). The generator is reproducible and the committed file is current. Its header names the regeneration command. Each rule mutant is killed by at least one vector.
- No PowerShell was installed where this was written, and no C# compiler was available. The PowerShell test and the C# source are therefore checked by reading and by the Python parity only. CI (pwsh 7) and the machine's Windows PowerShell 5.1 have not run them, and no PowerShell result is claimed here.

**Not done in this step (open, with the reason).**

1. The call sites: `Invoke-Stop`, `Stop-HomingSearch`, the door, and the PLC text built from the legs with its `REFUSAL_FA` entry. These are step S6. Its tests extend `test_head_plc_door.ps1` (Fire before `$s.lock`, the nudge before the STOP_REQ bytes) and `test_head_plc_stop_leg.ps1` (the door resolves the type with no Add-Type).
2. The server does not yet call `SetEndpoint`, `SetNudgePort`, `StartKeeper` or `Reset`, so no nudge is sent and no keeper runs. Steps S6 and S7 wire them.
3. No surface reads the keeper's verdict. `/api/status.stop_legs` and the head leg of `New-StopLegs` are S6.
4. Whether a loss of #3 while armed should enter a safe state is open, as `docs/HEAD-BACKEND.md` section 2.8 and decision 16 say, and this step does not decide it.
5. Nothing has been run on the machine, and no PowerShell test has been run in any environment.

**Commit order.** This entry and the design-document notes are the first commit, "SAFETY-RESIDUALS and design docs: step S5". The code, the vectors and the tests are the second, "step S5: head PLC stop leg, keeper and parity vectors".

## 2026-11-03 (software, nothing fitted) - step S6: the head PLC stop leg wired into the stop core, the homing stop and the door, under plc-sim and plc-bench only

**What this is.** Step S6 of `docs/HEAD-BACKEND.md` section 10, whose row names the step, and sections 6.2 to 6.4 and 8.3 of that document, which it implements. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion or powers anything. The step's tests run against loopback sockets, a loopback mock PLC (`head-plc/host/mock_plc_serve.py` on 127.0.0.1) and stubs. It adds, in `headplc.ps1`:

- **`Start-HeadPlcStopLeg`**, which runs only under `plc-sim` and `plc-bench`. It compiles the leg's C# source with `Add-Type` when the type is not yet there, sets the leg's endpoint to `plc.host` and `plc.port` from `head-backend.json`, and starts its keeper. Any failure leaves the head leg `NOT SENT`, with the reason.
- **`Invoke-HeadPlcStopFire`**, which makes one `Fire` of the leg for a stop and returns `SENT`, `COALESCED` or `NOT_SENT`, with a reason and the fire's sequence number. The server calls it only behind the backend test.
- **`Update-HeadPlcStopVerdict`**, which the tick calls. It moves the latest stop's head leg to the keeper's verdict once that verdict is final, and returns the stop's legs when it changed them.

And, in `webui-server.ps1`:

- `Invoke-Stop` fires once after `Set-StopHalts` and before `RAPIDSTOP` and the vendor boards. `Stop-HomingSearch` fires after `Set-StopHalts` and before its board frames.
- The second stop door calls the leg's `Fire` **before `$s.lock` is taken**, through `$stopSync.headPlcStopType`, a type name that the door's runspace resolves with `-as [type]`. The runspace has no `Add-Type` and no `headplc.ps1` function.
- `New-StopLegs` reads the head leg from the fire outcome. `SENT` and `COALESCED` give `SENT NOT CONFIRMED`, with the verdict pending and `coalesced` set for a coalesced write. `NOT_SENT` gives `NOT SENT`, with the reason.
- `Invoke-SoftwareStop` writes the PLC text built from the legs when the backend is not `vendor-udp`: the leg's state, the vendor's ZMC clause, the NOT SENT clause for the gantry frames, and the 106r warning word for word.
- The door's `legs:` line reads the fire outcome under a PLC backend.
- The tick writes one more `stop.legs` row, and one console line, when the head verdict of the latest stop is final.
- `webui/index.html` gains a REFUSAL_FA function entry for `SOFTWARE STOP (head PLC): `, placed before the vendor's `SOFTWARE STOP: ` entry.

**Deviations, each labelled "pending decision 16" in the code.** Decision 16 is not decided by this entry. Decision 17 is not used. Decision 15 stays DECIDED (option A).

1. `Invoke-Stop` fires even when `Stop-HomingSearch` or the door already fired for the same stop, so a door stop under a PLC backend sends two STOP_REQ writes. The second is harmless, because a stop is idempotent, but the design's order does not name it. The record keeps the latest fire's outcome.
2. The PLC software-stop text's NOT SENT clause lists the gantry frames only, because the head leg has its own clause. The journal's `frames_not_sent` still lists `STOP_REQ head PLC` when that write did not leave.
3. The head verdict reaches the record from the tick, not from a wait inside the stop core. `verdict_ms` is not measured, so it is null.
4. The PLC text's closing sentence says that the gantry board returns no acknowledgement. The design's wording, that no board confirms receipt, would be false for an ACKNOWLEDGED leg, which is a read-back of the PLC's latch.

**What the step does not change.**

- `vendor-udp` stays the default. Its frames and their order do not change. Under `vendor-udp` every new branch is skipped: the backend test is false, and no headplc function is called. `Invoke-SoftwareStop`'s vendor text is the same statement, unedited.
- The leg runs under `plc-sim` and `plc-bench` only, as the row says. Under `plc-t13` and `plc-machine` no leg is fired, and the head leg of a software stop stays `NOT SENT`, labelled as not wired for that backend. Under `refused` nothing is fired either.
- No sidecar, HL1 line, STOPACK, gantry token or ZMC command is added. The nudge port is not set, so `Fire` sends no nudge from the server in this step. The H15 order of `docs/HEAD-BACKEND.md` section 6.3 is therefore not yet in force in the server; it needs step S7.
- No gate moves. `docs/HEAD-PLC-GATE.json` is not touched, the verdict stays NO-GO, and nothing is written between the gate markers of this file.
- No PLC contract, ladder, register or C# source changes. `head-plc/regmap.json`, `head-plc/host/plc_link.py` and the C# source of `headplc.ps1`, with its SHA-256 pin, are unchanged.
- `SafetyResidual::AS_BUILT` (`smt-contract/src/safety_state.rs`) and the `smt-contract` crate are unchanged. No safety function is added.

**Residual 8, as it stands after this step.**

- ⚠ Under `plc-sim` and `plc-bench` a software stop now writes STOP_REQ to the head PLC. Residual 8 is closed **in code** for those two modes: a stop's legs carry one outcome per controller, and the most a stop can acknowledge is 2 of 3 (the ZMC leg and the head leg). An acknowledged head leg means that the PLC latched the stop and consumed STOP_REQ, and that its count moved. It is not a measurement that anything stopped (residual 11 of `docs/HEAD-BACKEND.md`).
- ⚠ Residual 8 is not closed physically. It is not closed under `plc-t13` or `plc-machine`, where no head stop is fired. The E-stop is still the only stop known to reach all three controllers.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server.
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ The E-stop is the only stop known to reach all three controllers. Under `plc-t13` and `plc-machine` the head leg of a software stop reaches no device. Under `plc-sim` and `plc-bench` it reaches the PLC only through its own stop write, and a verdict of ACKNOWLEDGED does not show that anything stopped.
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated. Its interlocks are not a safety function.
- ⚠ A stop must reach three controllers over three links. The arm gate and the admission check are per command, not per link.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped (residual 11 of `docs/HEAD-BACKEND.md`).
- ⚠ Under `plc-sim` and `plc-bench` the server sends no nudge in this step, because there is no sidecar and so no nudge port. The generation that the nudge would move before a write is therefore not moved. A command issued before the stop can still reach the PLC after it, over a window wider than the microseconds H15 states (`docs/HEAD-BACKEND.md` section 6.3, recorded in section 12.16).
- ⚠ Two STOP_REQ writes can leave for one stop under a PLC backend (deviation 1 above). Neither write is a safety function.
- Residuals 9 to 13 of `docs/HEAD-BACKEND.md` (the PLC's counts, the PLC's interlocks, the axes refused under R8, the unconfirmed Z home, and the E-stop's effect on the head) are unchanged by this step, and this step does not close any of them.

**Checks the step is written to pass.**

- `scripts/test_head_plc_door.ps1` (extended): the door's `Fire` is textually before the take of `$s.lock` in `Invoke-SentinelDoor`; the worker resolves the leg by `$stopSync.headPlcStopType` with `-as [type]` and has no `Add-Type`; under a PLC backend with no compiled leg the record holds a `NOT_SENT` head fire, no head datagram is sent, and the 202 legs line names the head PLC leg as not sent with its reason.
- `scripts/test_head_plc_stop_leg.ps1` (extended): check (9) is restated for step S6, so that only `headplc.ps1` calls the leg by name, and the door's worker does not name it at all.
- `scripts/test_head_plc_stop_core.ps1` (new): under `plc-sim`, `Invoke-Stop` and `Stop-HomingSearch` reach the leg only through `Invoke-HeadPlcStopFire`, make no token request and call no `Test-StopRequested`; `New-StopLegs` reads `SENT`, `COALESCED` and `NOT_SENT` from the record; the PLC software-stop text is built from the legs, keeps the warning sentence word for word and the vendor's ZMC clause; and against `head-plc/host/mock_plc_serve.py` on 127.0.0.1 the legs reach 2 of 3, the head leg moving from `SENT NOT CONFIRMED` to `ACKNOWLEDGED` when the tick's verdict update runs.
- `scripts/test_head_plc_ui_strings.mjs` (new): the REFUSAL_FA PLC entry gives the E-stop sentence and the 106r warning for each of the three head outcomes, does not match the vendor's `SOFTWARE STOP: ` text, and names a NOT SENT gantry frame.
- `scripts/test_head_backend_isolation.ps1` (updated): the list of headplc functions that `webui-server.ps1` calls grows from five to eight (`Invoke-HeadPlcStopFire`, `Start-HeadPlcStopLeg`, `Update-HeadPlcStopVerdict`), each still behind the backend test or its `${function:}` guard inside a try.
- `scripts/test_stop_core.ps1`, `scripts/test_stop_legs_vendor.ps1`, `scripts/test_stop_order.ps1` and `scripts/test_head_plc_python.ps1` are not edited. Their pins hold for the code as written: the call lists of `Invoke-Stop` and `Stop-HomingSearch` do not change, and the vendor texts are the same statements.

No PowerShell was installed where this step was written, so the PowerShell tests above were checked by reading only. Only the `.mjs` test and the Python tests were run, and the step does not claim a PowerShell result in any environment.

**Not done in this step (open, with the reason).**

1. **plc-t13 is not fired.** The row names `plc-sim` and `plc-bench` only. The stop-only T13 mode of `docs/HEAD-BACKEND.md` section 1.4 needs its head leg to be fired before any T13 window is run, so no T13 window may be committed until this is extended and recorded.
2. **The nudge port and the HL1 `STOPPED` line** are step S7. The verdict's STOPACK is steps S7 and S8.
3. **Whether a loss of #3 while armed enters a safe state** (`docs/HEAD-BACKEND.md` section 2.8) is open, and this step does not decide it.
4. **`verdict_ms` is not measured.**
5. **The door's nudge-before-write order is checked statically only.** The leg's own order of nudge and write is the step S5 test's.
6. **The C# source of step S5 has never been compiled by a PowerShell run,** so the `Add-Type` path that this step calls at start-up is unverified until the tests run.
7. **No PowerShell test has been run in any environment,** including the machine's Windows PowerShell 5.1.

**Commit order.** This entry and the design-document notes are the first commit, "SAFETY-RESIDUALS and design docs: step S6". The code, the pins and the tests are the second, "step S6: head PLC stop leg in the stop core, the homing stop and the door".

## 2026-11-03 (software, nothing fitted) - step S6 addendum: the local PowerShell run and its four fixes

This addendum corrects open items 6 and 7 of the step S6 entry above, which said that no PowerShell test had been run in any environment. It does not change that entry's text or its warnings.

- **Run.** The full suite (`scripts/run_ps_tests.ps1`, pwsh 7.4.14 on Linux, page tests with node 22) was run on the S6 head e42e3da. It gave 58 passed and 5 failed. The golden test failed as it always has, because its file is not committed. The other four were `test_event_log`, `test_safe_state_output`, `test_stop_core` and `test_stop_legs_vendor`, the same four CI showed.
- **Causes, all in the code and the tests and none in the stop path's behaviour.** (1) `Invoke-StopHeadPlcFire` is called by `Invoke-Stop` and `Stop-HomingSearch`, but three test files load functions from a named list, and that list did not have it. (2) `Invoke-SoftwareStop` chose the vendor text with the raw `$script:headBackend`, while `New-StopLegs` reads an empty value as `vendor-udp`. Under the server's own start-up these agree, because `$script:headBackend` is always set; the difference showed only where a test leaves the variable empty. The two now read it the same way. (3) `test_stop_legs_vendor` matched a substring of the `lastStop` assignment that step S6 had lengthened by one field, `head_seq`.
- **Result after the fix.** The four tests pass locally. The head-plc Python suite (52 tests), the page test for the head PLC strings, and the head-plc, stop-order, stop-first, stop-during-homing, head backend, isolation, translate and resolve tests pass locally.
- **Open, not fixed here.** `test_stop_sentinel` has one check that the RAPIDSTOP(2) must follow the POST within 200 ms. In this sandbox it failed at 209 to 229 ms in 3 of 7 runs on the S6 tree, and in 0 of 4 runs on the S5 head 6a8c5c9. Nothing on the vendor path of the S6 code runs in the window the check measures, and the check's own info line shows the same stop timing on both trees. This is recorded as a timing observation, not a regression. The 200 ms bound is not relaxed. CI passed this test on e42e3da.
- **Still open.** No run on Windows PowerShell 5.1 or the machine PC. Plc-t13 is still not fired. Decisions 16 and 17 are still open. The double STOP_REQ on a stop that a second door or a homing stop already fired is still pending decision 16.

## 2026-11-03 (software, nothing fitted) - step S7: the head PLC sidecar skeleton, its HL1 link to the server, the lease, the Reset window cap, supervision, the Reconnect route, the launcher match and BYE

**What this is.** Step S7 of `docs/HEAD-BACKEND.md` section 10, whose row names the step, and sections 2.1 to 2.7, 6.3 and 7.1 to 7.3 of that document, which it implements in part. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion, arms anything or powers anything. The sidecar opens no connection to any PLC or board. Its tests run on loopback sockets, on the stdlib, and on stubs. This entry is written before the code, as the standing rule requires. It adds:

- **`head_link_service.py`** at the repo root, the sidecar skeleton, started by the server as `python -I "<root>\head_link_service.py" --parent-pid <pid> --host <ip> --port <p> --mode <mode>`. It loads `head-plc/host/plc_link.py` by its explicit path and registers it in `sys.modules` before it runs the module. It binds TCP and UDP on `127.0.0.1` only, prints `HL1 READY port=<tcp> nudge=<udp>` as its only stdout line, then closes its stdout and sends its output to `logs/head_link_service.log`, which is size-capped and rotated. The HELLO token comes on its stdin, and EOF on stdin means the parent is gone. It accepts one HL1 connection, whose first line must be `HELLO token=<128-bit hex> pid=<n> main_tid=<n>`, or the connection is closed. It accepts `LEASE` lines whose `tid` equals `main_tid`. It applies the Reset window cap of 60 s. It has a parent watch, an orphan exit (no HELLO within 5 s of start, or no lease for 5 s while not armed), a `BYE` that flushes its outbox with a 500 ms bound and exits, a non-blocking writer thread with an ordered queue for replies and one coalesced slot for `ST`, and a UDP nudge listener for `STOPPED src=<door|main> fire=<n>`. A nudge, an HL1 `STOPPED` line and an observed STOP_EPOCH advance each move the sidecar's stop generation.
- **`headplc.ps1`**, the sidecar's process functions: the command line with the server's quoting copy, the READY line's parse, the start (READY within 5 s, connect within 2 s, HELLO, the token on stdin, the nudge port passed to `HeadPlcStopLeg.SetNudgePort`), a non-blocking HL1 send where `WOULDBLOCK` is HL1 loss, the lease line, the supervision backoff (1, 2, 5 and 10 s, at most five restarts in five minutes, then stopped until the operator acts), the Reconnect function, and the BYE-and-kill stop. `Invoke-HeadPlcStopFire` sends the server's HL1 `STOPPED gen=<n> epoch_seen=<e>` line after the leg's `Fire` returns.
- **`webui-server.ps1`**, under the backend test only (`plc-sim` and `plc-bench`): the sidecar starts after the stop leg starts; the lease is sent and the supervision run once per pass of the main loop; `POST /api/head-plc/reconnect` is a new route, refused with `head_plc_reconnect_busy` while a run is active or paused or while the machine is armed, and not on the busy allowlist; and the shutdown block sends `BYE`, waits up to 1 s for the exit, and kills the process if it has not gone.
- **`Launch-SMT-Studio.ps1`**, `Stop-Ours`: a command line that contains `\head_link_service.py` is matched as `head_link`, and `scripts/test_launcher_journal.ps1` pins it.

**What the step does not change.**

- `vendor-udp` stays the default. Every new call from existing code sits behind the backend test or the function guard. The vendor frames and their order do not change (`scripts/test_vendor_udp_golden.ps1` and `scripts/test_stop_legs_vendor.ps1` are not edited).
- No PLC connection exists yet. #1 `main` and #2 `hb` are step S8, and #3 `stop` is unchanged. The sidecar sends no `ST`, `LINK`, `GRANT`, `HOST_HB`, `ARM`, `CFG` or `STOPACK`. A request the sidecar cannot yet serve (`REQ`, `CFG`, `TOK`, `REL`, `RESOLVE`, `ACKRESTART`, `STOPACK`, `SUSPECT`) is answered `REFUSED` or `DENY` with `why=not_wired`, so that nothing waits for a reply that never comes.
- No motion, no ZMC call, no gantry or feeder frame, and no frame to a head address. The sidecar's sockets are loopback only, and the nudge goes to `127.0.0.1` only.
- The nudge port is now set, so under `plc-sim` and `plc-bench` `Fire` sends its nudge datagram before the STOP_REQ bytes, as `docs/HEAD-BACKEND.md` section 6.3 has it. That is the send order only. The honest limit of section 6.3 stands: a write the link worker has already put on #1 can still reach the PLC before or after STOP_REQ. Pending decision 16, which is not decided here.
- `docs/HEAD-PLC-GATE.json` is not touched. The verdict stays NO-GO with G0 to G8 open, and nothing is written between the gate markers of this file.
- `head-plc/` is not changed: `plc_link.py`, `regmap.json`, `mock_plc_serve.py` and the ladder are as they were.
- No journal kind is added and no cause is registered (`docs/JOURNAL.md` and `journal_store.py` are not changed). The sidecar's own log file is not a journal row.
- `SafetyResidual::AS_BUILT`, `smt-contract` and the C# source of the stop leg (with its SHA-256 pin) are unchanged. No safety function is added.

**Departures and readings, each stated.** None of them decides a numbered decision.

1. **The lease is sent from the main loop, not from the tick.** `docs/HEAD-BACKEND.md` section 2.4 names the tick's `Update-HeadPlcLink` and `Step-HeadPlcLink` as the senders. Step S7 does not touch `Invoke-MachineTick`, and `Step-HeadPlcLink` is step S8. The main loop runs on the main thread and about as often as the tick, but it does not run during a request's wait, so a 30 s homing wait sends no lease. Until S8, a sidecar that the server started sees no lease for 5 s while it is not armed, exits as an orphan, and the supervisor restarts it. After five restarts in five minutes the supervisor stops until the operator presses Reconnect. This happens under `plc-sim` and `plc-bench` only, and nothing beats in S7, so it has no effect on any PLC. It is noise in the log and a stopped status, and step S8 removes it.
2. **The Reset window reading.** "At most 60 s from its first appearance" is read as: the window opens at the first `resetwin=1` lease of a run of such leases, is honoured for 60 s, and is then ignored until a lease with `resetwin=0` has been seen. A new window needs a new run. This is a reading of the design's words, and it is written so that a stuck `resetwin=1` cannot hold the window open.
3. **The parent-death STOP_REQ is not written in S7.** Section 7.3 has the sidecar write STOP_REQ once on #2 when its parent dies while the PLC is armed. #2 does not exist until S8. Nothing can arm the PLC through the sidecar in S7, because no `ARM` is sent, so the case is not reachable in this step. Its place is pending decision 16 and step S8.
4. **The door's stop sends no HL1 `STOPPED` line.** The second stop door runs in a runspace with no headplc function, and the HL1 socket belongs to the main thread. The door's stop is therefore covered by the leg's own nudge alone. A lost nudge is then not recovered for a door stop until S8, which states the same limit in section 6.3.
5. **The Reconnect refusal's text is English in S7.** The Persian text of `head_plc_reconnect_busy` in section 8.3 is step S13's work, with the other Persian strings.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server. The head PLC's Z limits apply only to commands that carry a valid count (residual 4 of `docs/HEAD-BACKEND.md`).
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. S7 adds no model of a stop accepted by two of the three. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
- ⚠ The sidecar is not a safety function. Its lease, its Reset window and its orphan exit are host-side rules that the PLC does not see. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11 of `docs/HEAD-BACKEND.md`). The stop generation that the nudge moves has nothing queued to drop in S7, so it has no effect on any write yet.
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
- ⚠ The nudge is loopback UDP, so its arrival is not ordered with the PLC write. The section 6.3 window stands.

**Checks the step is written to pass.**

- `head-plc/host/test_head_link_service.py` (new, run by `scripts/test_head_plc_python.ps1` through `python3 -I -m unittest`): the explicit-path import with the `sys.modules` registration, and a decoy `plc_link.py` in the working directory that is not imported; the absolute-path start from another working directory; READY on stdout, stdout at EOF after READY, and the log file; malformed HL1 lines dropped and counted; the HELLO token (a wrong token is closed, the right one is kept); `tid` checked on LEASE; the Reset window cap at 0, 59 and 61 s and its re-arming on `resetwin=0`; the beat conditions (never in `plc-t13`, never without a link, never while the stop generation differs from the armed one unless the Reset window is open); the orphan exit with no HELLO and with no lease; the parent exit on stdin EOF and on a dead parent pid; BYE with exit code 0; the nudge and the HL1 `STOPPED` line each moving the generation, and a malformed or unknown-source nudge not moving it; the observed STOP_EPOCH advance moving it once per advance; the writer: an `ST` put while the reader is stalled replaces the unsent one and the call returns at once, and the ordered queue refuses past its bound.
- `scripts/test_head_plc_link.ps1` (new, the S7 part of its row, by reading only in this environment): the pure functions of `headplc.ps1` (the command line, the READY parse, the backoff, the restart window, the refusal of the Reconnect route while a run is active or paused or the machine is armed), and static checks of the server's new calls (each behind the backend test or a function guard, the route not on `$readOnly`, the shutdown BYE).
- `scripts/test_head_backend_isolation.ps1` (its list of the headplc functions that `webui-server.ps1` calls grows by the new calls).
- `scripts/test_launcher_journal.ps1` (the Stop-Ours pin is extended with a command line in the server's form).
- `scripts/test_run_busy_allowlist.ps1` is not edited. It parses every `$urlPath -eq "/api/..."` comparison, so the new route is in its matrix and must be refused while a run runs.

**Status of the checks.** The Python tests were run in this environment with python 3.13, under `python3 -I`. No PowerShell is installed in this environment, so every `.ps1` file was checked by reading and by the encoding guards only, and no PowerShell test has run in any environment, including Windows PowerShell 5.1 and pwsh 7.

**Commit order.** This entry and the superseded-statement markers in `docs/HEAD-BACKEND.md`, `docs/HEAD-PLC.md` are the first commit, "SAFETY-RESIDUALS and design docs: step S7". The sidecar, the server's changes, the launcher and the tests are the second, "step S7: head PLC sidecar skeleton, the HL1 link, the lease and supervision".

## 2026-11-03 (software, nothing fitted) - step S7 addendum: the Python sidecar is in the tree, the server-side items are not, and the step is partial

This addendum corrects the entry above where it says what the step adds. It does not change that entry's text or its warnings.

- **Written.** `head_link_service.py` at the repo root, and `head-plc/host/test_head_link_service.py`, as the entry describes for the sidecar. The second commit's subject is "step S7: head PLC sidecar skeleton and its HL1 rules". Its tests were run under `python3 -I` (Python 3.13): the whole `head-plc/host` suite, 110 tests, passes, and none is skipped. Six defects injected one at a time into the sidecar were each caught by a test.
- **Not written.** Nothing under `headplc.ps1`, `webui-server.ps1`, `Launch-SMT-Studio.ps1`, `scripts/test_launcher_journal.ps1`, `scripts/test_head_backend_isolation.ps1` or the new `scripts/test_head_plc_link.ps1` is changed in this step. Under `plc-sim` and `plc-bench` the server therefore starts no sidecar, sends no lease and no nudge port, and has no Reconnect route. The run's behaviour is unchanged. Why the server side was left out: `headplc.ps1` is forbidden by its own isolation test from naming a socket class, so its TCP client belongs in `webui-server.ps1`, and the isolation and busy-allowlist tests pin every new call and route. No PowerShell is installed where this was written, and a parse error in `webui-server.ps1` would stop the server at load. The list of items, and the step that owns each, is in the S7 status of `docs/HEAD-BACKEND.md` section 10.
- **Consequence for the entry above.** Its "What the step does not change" list holds for the code that is in the tree. Its list of what the step adds, its "Departures and readings" items 1, 3 and 5 (which describe the server's lease, the parent-death write and the Reconnect text), and its checks for `headplc.ps1`, `webui-server.ps1`, the launcher and the PowerShell tests describe work that is not yet done. Departures 2 and 4 describe the sidecar and the door, and they stand.
- **Windows branch.** The sidecar's Windows parent watch (`_parent_alive_windows`, ctypes) is checked by reading only. The tests run the POSIX branch.
- ⚠ **Residuals, unchanged.** This addendum closes none of them. The E-stop, the lack of EDM and guard interlock, the lack of an enforced travel limit, racking, the vendor boards' lack of acknowledgement, the 106r effect, the three-controller gap, residual 8 and the PLC's uncertified firmware all stand as the entry above restates them.
- **Gate and decisions.** `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO. Decisions 16 and 17 are not decided. Decision 16 still governs the parent-death write and the nudge's place in the stop arrangement, and both remain open with step S8.

## 2026-11-03 (software, nothing fitted) - step S7b: the server side of the head PLC sidecar

**What this is.** Step S7b of `docs/HEAD-BACKEND.md` section 10, which finishes step S7. S7 is partial on the branch: its docs commit 93dcbeb and its Python sidecar commit aeb0561 are pushed, and its server-side items are not. This entry is written before the code, as the standing rule requires. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion, arms anything or powers anything. The sidecar still opens no connection to any PLC or board: #1 `main` and #2 `hb` are step S8. The only traffic this step adds is on loopback (127.0.0.1): the HL1 line between the server and the sidecar, and the UDP nudge.

**What the step changes (the code commit, as planned here).**

- `headplc.ps1`, the sidecar's process functions. The command line in the server's quoting form, with a copy of the quoting rule of `scripts/run_ps_tests.ps1` (not shared with the Python). The READY line's strict parse. The HELLO line. The token: 128 random bits, written to the sidecar's stdin after READY and never put in argv. The lease line. A non-blocking HL1 send in which WOULDBLOCK (10035), a short write and any other error are HL1 loss, and are never retried. The supervision backoff of 1, 2, 5 and 10 s, at most five restarts in any five minutes, then `stopped` until the operator presses Reconnect. The Reconnect refusal (`head_plc_reconnect_busy`, while a run is active or paused, or the machine is armed). The BYE-and-kill stop. `Invoke-HeadPlcStopFire` now also sends the HL1 line `STOPPED gen=<n> epoch_seen=<e>` after the leg's Fire returns.
- `webui-server.ps1`, under the backend test only (`plc-sim` and `plc-bench`). The sidecar starts after the stop leg has started, before the request loop. `SetNudgePort` is called on the leg after READY. The lease is sent and supervision is run once per pass of the main loop, after the tick, and never inside a request's wait. `POST /api/head-plc/reconnect` is added: refused with `head_plc_reconnect_busy` as above, not on `$readOnly`, and on no busy allowlist. The shutdown block sends BYE, waits up to 1 s for the exit, and kills the process if it has not gone. The TCP connect and the HL1 socket live here, because `headplc.ps1` may not name a socket class.
- `Launch-SMT-Studio.ps1`, `Stop-Ours`: a command line that contains `\head_link_service.py` is matched as `head_link`.
- `scripts/test_head_plc_link.ps1` (new). `scripts/test_head_backend_isolation.ps1`: the `$wantHits` list grows by each new headplc function that `webui-server.ps1` calls, in the same commit. `scripts/test_launcher_journal.ps1`: the Stop-Ours pin, with a command line in the server's form.

**What the step does not change.**

- `vendor-udp` stays the default. Its frames and their order do not change, and `scripts/test_vendor_udp_golden.ps1` and `scripts/test_stop_legs_vendor.ps1` are not edited. Every new call from existing code sits behind the backend test or a function guard.
- `head_link_service.py` and `head-plc/` are not changed. The sidecar's protocol is as step S7 wrote it. The sidecar sends no `ST`, `LINK`, `GRANT`, `HOST_HB`, `ARM`, `CFG`, `STOPACK` or `RES` that a request caused, and a request it cannot serve is answered as S7 has it.
- No PLC connection exists. No motion, no ZMC call, no gantry or feeder frame, and no frame to a head address. Every socket this step opens is a loopback socket.
- `docs/HEAD-PLC-GATE.json` is not touched, and the verdict stays NO-GO. Nothing is written between the gate markers of this file.
- No journal kind is added and no cause is registered (`docs/JOURNAL.md` and `journal_store.py` are not changed). The supervisor's state is held in memory and written to the sidecar's own log. No `/api/status` field is added. So a restart or a stopped supervisor is not visible in any journal row or status field in this step.
- `SafetyResidual::AS_BUILT`, `smt-contract` and the C# source of the stop leg (with its SHA-256 pin) are unchanged. No safety function is added.
- Decisions 16 and 17 of `docs/HEAD-BACKEND.md` section 12 are not decided. Decision 16 still governs the parent-death STOP_REQ on #2 (step S8), the nudge's place in the stop arrangement, and the double STOP_REQ of section 6.2. Decision 17 is not reached by this step, since no R8 nozzle moves.

**Departures and readings, each stated.** None of them decides a numbered decision.

1. **Departure 1 of step S7 is now real in the code.** The lease is sent from the main loop, once per pass, and at most every 250 ms. A request that waits holds up the pass, so no lease is sent during that wait (section 7.3: never inside a request's wait). While the server is disarmed, a sidecar that gets no lease for 5 s exits as an orphan (`EXIT_NO_LEASE`), and the supervisor restarts it. Five such restarts in five minutes stop the supervisor until the operator presses Reconnect. Until step S8, this can happen under `plc-sim` and `plc-bench` after a request that waits more than 5 s (a 30 s homing sweep, for example). Its only visible sign is the supervisor's stopped state, which no page shows yet. Nothing beats in S7b, so no PLC sees it. Step S8 removes it.
2. **The sidecar starts under `plc-sim` and `plc-bench` only.** Section 2.2 of `docs/HEAD-BACKEND.md` says the server starts it when the backend begins with `plc-`. For step S7b that is narrowed to these two modes, as the step's brief has it. `plc-t13` and `plc-machine` start no sidecar in this step.
3. **Reconnect clears the restart history.** The operator's press starts a new budget, so a supervisor that has stopped after five restarts can start the sidecar again at once. Without the clear, the stopped state would last five minutes after the press. This is a reading of section 2.6, and it is recorded here.
4. **The lease's fields in S7b.** `resetwin=0` always, because no route opens the Reset window until step S11. `armgen=0`, because no ARM is sent in S7b. `stopgen` is the server's count of stops served under `plc`, kept in `headplc.ps1`. With no ARM and no window, the sidecar's beat conditions cannot hold in S7b, so no beat is ever written.
5. **The HL1 `STOPPED` line.** It is sent after every `Invoke-HeadPlcStopFire` under `plc`, including the case where the leg is not loaded, so that a stop the server served moves the sidecar's generation even when the leg could not fire. `gen` is the server's stop count. The nudge carries the leg's own fire number. `epoch_seen=0`, because the server reads no ST before step S8.
6. **The start order.** The sidecar's token goes to its stdin after READY, not before. The HELLO follows the TCP connect (2 s bound). `SetNudgePort` follows READY, as section 2.2 has it. The sidecar starts before the request loop, not on the line of the stop leg's start, because a webui function cannot be called before the file defines it. It still starts after the stop leg.
7. **The shutdown block.** It sends BYE, waits up to 1 s, and kills the process. The stop leg's keeper is not disposed (section 7.3, step 3). That is left for a later step, as the process exit and the keeper's background thread end with the server process.
8. **A failed start.** No READY within 5 s, no connect within 2 s, a failed HELLO send, a `link.python` that is not an absolute path or does not exist, and a process that exits before READY all count as a loss, and go through supervision.
9. **Windows PowerShell 5.1 and pwsh 7.** The new code is checked by reading for 5.1 (no ternary, no null-conditional or null-coalescing operator, no pipeline chain, nothing else 5.1 lacks). A PowerShell test is reported as passed only when it was run here and passed.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server. The head PLC's Z limits apply only to commands that carry a valid count (residual 4 of `docs/HEAD-BACKEND.md`).
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. S7b adds no model of a stop accepted by two of the three. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
- ⚠ The sidecar is not a safety function. Its lease, its Reset window, its orphan exit and its supervisor's restart budget are host-side rules that the PLC does not see. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11 of `docs/HEAD-BACKEND.md`). The HL1 `STOPPED` line moves the sidecar's stop generation, and nothing is queued to drop in S7b, so it has no effect on any write yet.
- ⚠ While the sidecar is down, restarting or stopped, the nudge and the HL1 `STOPPED` line have nothing to reach. The stop leg on #3 belongs to the server and does not depend on the sidecar. Nothing in S7b depends on the sidecar, so no stop is lost in this step. That changes when step S8 makes the sidecar's links carry beats and writes.
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
- ⚠ The nudge is loopback UDP, so its arrival is not ordered with the PLC write. The section 6.3 window stands.

**Checks the step is written to pass.**

- `head-plc/host`, the Python suite under `python3 -I` (110 tests, unchanged: `head_link_service.py` is not edited).
- `scripts/test_head_plc_link.ps1` (new): the pure functions of `headplc.ps1` (the command line and its quoting, the READY parse, the HELLO and lease lines, the backoff, the restart window, the Reconnect refusal, the send classification with a stub socket, the STOPPED line under `plc-sim` with and without a socket, the lease's main-thread check), a real loopback socket that is never read, to show that a full socket is WOULDBLOCK and is not retried, and static checks of the server's new calls (each behind the backend test or a function guard, the route not on `$readOnly`, the route's refusal before its action, the lease and supervision at the top level of the main loop after the tick, the nudge port set after READY, the shutdown BYE).
- `scripts/test_head_backend_isolation.ps1`: the `$wantHits` list, and every new headplc call in `webui-server.ps1` inside a try and an if on the backend.
- `scripts/test_launcher_journal.ps1`: the Stop-Ours pin, with a command line in the server's form.
- `scripts/test_run_busy_allowlist.ps1`: the new route is in the matrix and is refused while a run runs.
- The full `scripts/run_ps_tests.ps1` under pwsh 7.4.14 in this environment. No Windows PowerShell 5.1 run has been done, and none is claimed.

**Commit order.** This entry, and the status marks in `docs/HEAD-BACKEND.md` section 10 and `docs/HEAD-PLC.md`, are the first commit, "SAFETY-RESIDUALS and design docs: step S7b". The code and the tests are the second, "step S7b: the server side of the head PLC sidecar". `docs/JOURNAL.md` and `head-plc/INTERFACE.md` are not changed, since no journal kind is added and `head-plc/` is left untouched by this step's brief.

## 2026-11-03 (software, nothing fitted) - step S7b addendum: the server side of the sidecar is in the tree, its tests have run, and four departures are stated

This addendum records what the step S7b code commit does and what its tests showed. It does not change the S7b entry above or its warnings.

- **Written.** The code commit, "step S7b: the server side of the head PLC sidecar", changes `headplc.ps1` (the sidecar's process functions, the non-blocking HL1 send and its WOULDBLOCK test, the supervisor, the Reconnect function, the BYE-and-kill stop, and the `STOPPED` line that `Invoke-HeadPlcStopFire` sends after the leg's `Fire` returns), `webui-server.ps1` (the sidecar starts after the stop leg starts, under `plc-sim` and `plc-bench` only; the nudge port is set after READY; the lease and the supervision run once per pass of the main loop, after the tick; the route `POST /api/head-plc/reconnect`; and the shutdown block sends BYE, waits up to 1 s, and kills the process if it has not gone), `Launch-SMT-Studio.ps1` (the `Stop-Ours` match of a command line that contains `\head_link_service.py`, as `head_link`), and the tests `scripts/test_head_plc_link.ps1` (new), `scripts/test_head_backend_isolation.ps1` (its `$wantHits` now names the 22 headplc calls the server makes), `scripts/test_launcher_journal.ps1` (the `head_link` pin) and `scripts/test_run_busy_allowlist.ps1`.

- **Results.** Run under pwsh 7.4.14 in this environment, from the step's working copy. Nothing here is a Windows PowerShell 5.1 run.
  - `scripts/test_head_plc_link.ps1`: 137 checks, 0 failures. Its first run had 2 failures, both in the WOULDBLOCK check, because the error code was read as the raw 10035 (departure 1 below). The code was changed to read the condition the way .NET reports it on this platform. The expectation was not weakened.
  - `scripts/test_head_backend_isolation.ps1`: 0 failures, with 22 names in `$wantHits`, equal to the names the server calls.
  - `scripts/test_head_plc_stop_core.ps1`: 35 of 35. `scripts/test_head_plc_stop_leg.ps1`: 86 of 86. `scripts/test_stop_legs_vendor.ps1`: 50 of 50.
  - `scripts/test_launcher_journal.ps1`: 0 failures, including the new check (9) for `head_link`. `scripts/test_run_busy_allowlist.ps1`: 96 checks, 0 failures.
  - `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py"`: 110 tests, OK.
  - The full `scripts/run_ps_tests.ps1 -Node /opt/node22/bin/node -TimeoutSec 280`: 63 passed, 1 failed, 0 not run. The failure is `scripts/test_vendor_udp_golden.ps1`, which reports that `scripts/golden/vendor-udp-frames.txt` is missing. That file has never been committed on this branch, and the same failure is on the step S1 head, so it is not caused by this step. It stays open until the golden is captured on the final head.
  - `scripts/test_stop_order.ps1` failed once in three CI runs of the S7 code commit aeb0561, and passed on the re-run and in the full local run above. Its checks depend on fixed short sleeps between queued requests. It is open, and it is not relaxed here.
  - A live check on a scratch copy, on loopback only, with `/usr/bin/python3`: `Start-HeadLinkProcess` received READY (TCP and nudge), wrote the token to stdin, sent HELLO and LEASE, sent STOPPED and BYE, and the process exited with code 0. The sidecar's log records `exit 0`. The scratch copy used a backslash-named file, because the server builds the path with a backslash. This was not run on the machine PC.

- **Departures, stated in the code and in this entry.** Departure 1 of the S7 entry (the lease comes from the main loop) is now real in the code. The S7 entry's departures 2, 4 and 5 stand.
  1. The WOULDBLOCK test (`Test-HeadLinkWouldBlock`) reads `SocketErrorCode`, not the raw 10035 that `docs/HEAD-BACKEND.md` section 2.3 names. On Windows the value is 10035. On Linux .NET reports the same condition as errno 11, so a raw comparison would miss it there. The design rule is unchanged: a WOULDBLOCK, or a short send, is HL1 loss and is never waited out. Section 2.3 carries a note beside the rule.
  2. The Reconnect route is refused in each case the brief requires, with two answers. While a run is active, the generic busy allowlist answers `run_busy` first, since the route is on no allowlist of its own. `head_plc_reconnect_busy` answers while the run is paused or the machine is armed. Its text is English until step S13.
  3. The stop leg's keeper disposal (`docs/HEAD-BACKEND.md` section 7.3, step 3) is not written. The shutdown block sends BYE, waits up to 1 s, and kills the process if it has not gone.
  4. Under `plc-sim` and `plc-bench` a request that waits more than 5 s stops the lease, so the sidecar exits as an orphan. The supervisor restarts it, and after five restarts in five minutes it stops until the operator presses Reconnect. This is noise in the log and a stopped status, with no effect on any PLC, and step S8 removes it. The supervisor's state is not in the journal or in `/api/status`, and no journal kind is added.
  - `plc-t13` and `plc-machine` start no sidecar in this step.

- **Not done, and not claimed.** No Windows PowerShell 5.1 run has been done. Its constructs were checked by reading and by check (2) of `scripts/test_head_plc_link.ps1`. The sidecar has not been started on the machine PC. Decisions 16 and 17 are untouched. `docs/HEAD-PLC-GATE.json` is not touched and the verdict stays NO-GO. `head-plc/` and `head_link_service.py` are unchanged in this step.

- **Residuals, restated and not softened.**
  - ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
  - ⚠ There is no external device monitoring (EDM) and no guard interlock.
  - ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server.
  - ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
  - ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
  - ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
  - ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
  - ⚠ The sidecar is not a safety function. Its lease, its Reset window and its orphan exit are host-side rules that the PLC does not see. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6.
  - ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
  - ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
  - ⚠ The nudge is loopback UDP, so its arrival is not ordered with the PLC write. The section 6.3 window stands.
  - ⚠ The `Stop-Ours` kill of `head_link` on a launch is a kill without a disarm. The launcher comment says so, with these residuals.

**Commit order.** This addendum and the in-place note in `docs/HEAD-BACKEND.md` section 2.3 are the third commit, "SAFETY-RESIDUALS: step S7b addendum". The code is the second, "step S7b: the server side of the head PLC sidecar". The S7b entry is the first, already on the branch as 224d494.

## 2026-11-03 (software, nothing fitted) - step S8: the head PLC link client in PowerShell (tickets, non-blocking submit, Step-HeadPlcLink and the lease), its wiring into the stop-serving waits and the tick, the link-down and PLC self-stop causes, and the wait texts; the sidecar's own connections to the PLC are not in this step

**What this is.** Step S8 of `docs/HEAD-BACKEND.md` section 10, whose row names the step. It implements the server's side of the HL1 link as that row and sections 2.1, 2.3 to 2.6, 2.8, 6.3, 7.1 and 7.2 of the design describe it. Nothing here sends a datagram to any machine address, writes to a PLC, commands motion, arms anything or powers anything. Every socket this step touches is the server's loopback HL1 socket to the sidecar, and under `vendor-udp` none is touched. This entry is written before the code, as the standing rule requires.

**What the step changes (planned; the code commit lands it).**

- `headplc.ps1`, on the main thread, under `plc-sim` and `plc-bench` only:
  - an HL1 line reader with the sidecar's rules (verb, key and value patterns, a line of at most 1024 characters, malformed lines dropped and counted);
  - a ticket table that moves only forward, never reports a later state than it received, and ends in a terminal state (`REFUSED`, `DROPPED`, `EXPIRED` or `LOST`) that nothing overwrites;
  - `Submit-HeadPlcLine`, the non-blocking submit: one `REQ` line on the non-blocking HL1 socket, returning `@{ ticket; state = 'SUBMITTED' }` at once. A WOULDBLOCK, a short write or any other error on the send is HL1 loss: the ticket is `REFUSED` and the link is marked lost;
  - a non-blocking drain of the HL1 socket (`Available` and `Receive`, never a blocking read), which keeps the newest `ST` line with its receipt time, the `LINK` state, the `RES` answers, and the grants, denials, `UNRESOLVED` and `RESTART` lines for later steps;
  - `Test-HeadPlcStStale`: the `ST` line is stale when its `age_ms` plus the time since its receipt is over 300 ms, judged after a drain;
  - `Step-HeadPlcLink`, the only lease sender besides the tick: it sends `LEASE` when one is due (250 ms), drains, and returns a stop cause or `$null`. It calls none of the tick's functions and never enters the safe state itself;
  - `Get-HeadPlcStepCause`, the causes of section 2.8, found only while the machine is armed: `head_plc_link_lost` (`LINK st=down`, or a stale `ST`), `head_plc_watchdog` (the PLC reads `STOP_LATCHED` or `WDOG_TRIPPED`, or `STOP_CAUSE` is `WATCHDOG`, or `STOP_EPOCH` moves), and `head_plc_fault` (a `FAULT` word that is not zero, or a `BOOT_COUNT` that changes while armed);
  - `Get-HeadPlcProblem`, the problem text that `Get-HeadBoardProblem` returns under `plc` (`head_plc_link_down`, `head_plc_contract`), judged from the newest `ST` as of the last drain;
  - `Get-HeadPlcCauseWords` and the wait text it builds: `Stopped: the head PLC <link was lost | watchdog tripped | reported a fault> during <what>.`
- `webui-server.ps1`:
  - `Test-StopRequested` calls `Step-HeadPlcLink` after its door check, under the inline backend test. A cause sets `$script:stopServedCause`, enters the safe state with that cause, and returns `$true`;
  - `Wait-AxesIdle` calls `Step-HeadPlcLink` on each pass under the same test;
  - `Wait-IdleServingStop`, `Exit-HomeSensor` and `Invoke-GantryHome` clear `$script:stopServedCause` on entry and pick the head-PLC wait text when a head-PLC cause was served. Under `vendor-udp` the cause is never set and the vendor text is unchanged;
  - `Update-HeadPlcLink` is the tick's step, inserted after `Update-BoardReports`. It calls `Step-HeadPlcLink` and enters the safe state with a cause when the machine is armed;
  - `Wait-HeadPlcTicket` waits for a ticket with a bound of 1500 ms, calling `Test-StopRequested` on every pass, and answers the state last received;
  - `Get-HeadBoardProblem` returns `Get-HeadPlcProblem` under `plc`;
  - `Invoke-HeadLinkPass` no longer sends the lease. It keeps the process, HL1-loss and supervision checks.
- `scripts/test_supervision.ps1` gains `Step-HeadPlcLink` in `$homingFns` and `Update-HeadPlcLink` in `$tickCallers`.
- `scripts/test_head_plc_link.ps1` is extended to the S8 part of its row. `scripts/test_head_backend_isolation.ps1` `$wantHits` names the new calls the server makes.

**What the step does not change.**

- `vendor-udp` stays the default. Its frames and their order do not change. Every new call from existing code sits behind the backend test or a function guard, with a try and a catch.
- `head_link_service.py`, `head-plc/` and `docs/JOURNAL.md` are not changed. **The sidecar's connections #1 `main` and #2 `hb` are not in this step**, so the sidecar still sends no `ST`, `LINK`, `RES` or `GRANT` line that a PLC produced. Under `plc-sim` the link is therefore down in practice, and nothing arms. The sidecar's STOPACK and `observe_stop_epoch` calls, the parent-death STOP_REQ on #2 and the listener that drops queued jobs on a generation bump are not in this step either.
- `Submit-HeadPlcOp` still answers `head_backend_refused` until step S9 wires the call sites. `Submit-HeadPlcLine` has no caller in this step, and no REQ is sent.
- No ARM, no CFG, no TOK, no RESOLVE and no ACKRESTART is sent. The lease carries `resetwin=0` and `armgen=0`, as in step S7b.
- `docs/HEAD-PLC-GATE.json` is not touched and the verdict stays NO-GO. Nothing is written between the gate markers.
- No journal kind is added. `head_plc_link_lost`, `head_plc_watchdog` and `head_plc_fault` are passed to `Enter-SafeState` as causes, and `journal_store.py` does not classify them yet (`docs/HEAD-BACKEND.md` section 8.4 names them, and no step's row owns their registration).
- `SafetyResidual::AS_BUILT`, `smt-contract` and the C# source of the stop leg (with its SHA-256 pin) are unchanged. No safety function is added.
- `test_head_plc_waits.ps1` is not written. Its claim, that a 30 s homing wait does not trip the PLC's watchdog, needs a sidecar that beats, and the beat needs connection #2 and an armed PLC. Both are later steps.

**Departures and readings, each stated.**

1. **The lease moves.** Step S7b sent the lease from `Invoke-HeadLinkPass`, once per main-loop pass, and noted that a wait longer than 5 s could orphan the sidecar (S7b departure 1, S7b addendum departure 4). From this step the lease is sent by `Update-HeadPlcLink` in the tick and by `Step-HeadPlcLink` in each stop-serving wait, as sections 2.1 and 7.1 have it. The orphan exit of a long wait is removed by this change, once the wait calls `Step-HeadPlcLink`.
2. **`Get-HeadPlcProblem` does not drain.** Section 2.5 says that code which did not drain drains first. A route that drained would have to keep any stop cause the drain found, and this step has nowhere to keep one. So the problem text is judged from the newest `ST` as of the last drain, and the tick drains on every pass.
3. **`Wait-HeadPlcTicket` sleeps 10 ms between passes**, not `Socket.Poll(20000 µs)` as section 2.4 has it. The socket is an object that `headplc.ps1` does not name, and a sleep keeps the wait's stop check on the same cadence as the other waits in `webui-server.ps1`.
4. **The staleness rule runs on every drain**, not only in the wait. A stale `ST` with the machine not armed is the link-down state of `Get-HeadPlcProblem`, not a stop.
5. **The head-PLC causes are registered in the wait texts and the safe-state reasons only**, not in the journal (departure list above).

**Decisions.** Decisions 16 and 17 of `docs/HEAD-BACKEND.md` section 12 are **not decided**. The parent-death STOP_REQ on #2 is pending decision 16 and is not written in this step. Nothing in this step decides the nudge's place or the double write. Decision 15 stays as recorded in the 2026-11-03 decision 15 entry.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server, and the head PLC's Z limits apply only to commands that carry a valid count.
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. This step adds no model of a stop accepted by two of the three. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
- ⚠ The lease, the staleness rule, the wait texts and the causes are host-side rules. They are not a safety function, and the PLC does not see the lease. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11 of `docs/HEAD-BACKEND.md`).
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
- ⚠ While the sidecar has no PLC connection, a head-PLC cause cannot come from the PLC at all. The link-down state is then the honest state, and it is not a measurement that the PLC is unreachable.

**Checks the step is written to pass.** `scripts/test_head_plc_link.ps1` (its S8 part), `scripts/test_supervision.ps1` (the two names), `scripts/test_head_backend_isolation.ps1` (the hit list), `scripts/test_head_backend_resolve.ps1` (unchanged expectations), `scripts/test_head_plc_stop_core.ps1`, `scripts/test_head_plc_stop_leg.ps1`, `scripts/test_head_plc_door.ps1`, `scripts/test_stop_legs_vendor.ps1`, `scripts/test_main_gap.ps1`, `scripts/test_launcher_journal.ps1`, `scripts/test_run_busy_allowlist.ps1`, and `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py"` (unchanged, since no Python file changes). The full `scripts/run_ps_tests.ps1` is run under pwsh 7.4.14 in this environment. Windows PowerShell 5.1 is not available here, so the 5.1 constructs are checked by reading.

**Commit order.** This entry and the in-place marks in `docs/HEAD-BACKEND.md` are the first commit, "SAFETY-RESIDUALS and design docs: step S8". The code and the tests are the second, "step S8: the head PLC link client in PowerShell". The third, "SAFETY-RESIDUALS: step S8 addendum", records what the tests showed and what is not done.

## 2026-11-03 (software, nothing fitted) - step S8 addendum: the link client is in the tree, its tests have run, and the step is partial

This addendum records what the step S8 code commit does and what its tests showed. It does not change the S8 entry above or its warnings.

- **Written.** Commit a9aa987, "step S8: the head PLC link client in PowerShell", changes `headplc.ps1` (the S8 section: the HL1 line reader, the ticket table, `Submit-HeadPlcLine`, the bounded drain, `Step-HeadPlcLink` with the lease, the three causes, and `Get-HeadPlcProblem`), `webui-server.ps1` (`Step-HeadPlcLink` in `Test-StopRequested` and `Wait-AxesIdle`, `Update-HeadPlcLink` in the tick, the `plc` branch of `Get-HeadBoardProblem`, `Wait-HeadPlcTicket`, `Get-ServedStopText`, the cleared stop cause in the homing and wait stops, and the lease moved out of `Invoke-HeadLinkPass`), `scripts/test_head_plc_link.ps1` (cases (10) to (14)), `scripts/test_supervision.ps1` and `scripts/test_head_backend_isolation.ps1` (the moved lease and the new names). The sidecar `head_link_service.py`, `head-plc/`, `docs/JOURNAL.md`, `docs/HEAD-PLC.md` and `docs/HEAD-PLC-GATE.json` are not changed. The gate verdict stays NO-GO, and nothing is written between the gate markers.

- **Results.** Run under pwsh 7.4.14 in this environment. Nothing here is a Windows PowerShell 5.1 run.
  - `scripts/test_head_plc_link.ps1`: 218 checks, 0 failures.
  - `scripts/test_supervision.ps1`: 112 pass, 0 fail.
  - `scripts/test_head_backend_isolation.ps1`: 27 checks ok, failures 0.
  - `scripts/test_head_backend_resolve.ps1`: 185 pass, 0 fail.
  - `scripts/test_head_plc_stop_core.ps1`: 35 pass. `scripts/test_head_plc_stop_leg.ps1`: 86 pass. `scripts/test_head_plc_door.ps1`: 26 pass. `scripts/test_stop_legs_vendor.ps1`: 50 pass. `scripts/test_main_gap.ps1`: 77 pass, ALL PASS. `scripts/test_launcher_journal.ps1`: 108 pass. `scripts/test_run_busy_allowlist.ps1`: 96 pass. All 0 fail.
  - `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py"`: 110 tests, OK.
  - The full `scripts/run_ps_tests.ps1 -Node /opt/node22/bin/node -TimeoutSec 280`: 63 passed, 1 failed, 0 not run, exit 1. The failure is `scripts/test_vendor_udp_golden.ps1`, which reports that `scripts/golden/vendor-udp-frames.txt` is missing. No commit on any branch has that file (`git log --all` finds none), this step does not touch `scripts/golden`, and the same failure is recorded in the S7b addendum above. It predates this step and is not fixed here, so the full run is not green. `scripts/test_head_plc_link.ps1`, `scripts/test_supervision.ps1`, `scripts/test_head_backend_isolation.ps1`, `scripts/test_head_backend_resolve.ps1` and `scripts/test_main_gap.ps1` passed in it, and so did `scripts/test_stop_order.ps1`, which the S7b addendum records as having failed once in CI.

- **What the tests showed.**
  - Three checks in cases (1) and (9) still expected the S7b lease in `Invoke-HeadLinkPass`, and failed once the lease moved to `Step-HeadPlcLink`. They were moved to the new place, as departure 1 below has it. No expectation was weakened.
  - On review, `Get-HeadPlcStepCause` was found to leave the epoch and boot baseline unset in its no-status branch, so a later arm could report a false `head_plc_fault`. The branch now returns `head_plc_link_lost` at once and does not touch the baseline.
  - A closed sidecar leaves `Available` at 0, so `Receive` never runs and the close went unseen. `Read-HeadLinkLines` now also checks `Poll(0, SelectRead)`, and case (12) covers it.
  - The first run of case (11) failed on one line. The list of malformed lines was written as `@(..., 'ST ' + ('a' * 1025))`, and in PowerShell the comma binds tighter than `+`, so the bare verb `ST ` was tested as a separate line. The parser accepts a bare verb by design, and the ST handler refuses it. The list was corrected, and a check was added that the handler refuses a bare ST. The parser was not changed.

- **Departures, stated.** The five departures in the S8 entry stand as the code has them: (1) the lease moves to the tick and to `Step-HeadPlcLink`; (2) `Get-HeadPlcProblem` judges from the last drain and does not drain itself; (3) `Wait-HeadPlcTicket` sleeps 10 ms between passes, not `Socket.Poll`; (4) the staleness rule runs on every drain; (5) the head-PLC causes appear only in the wait texts and the safe-state reasons, not in the journal.

- **Not done, and not claimed.** Step S8 is **partial**. Not written in this step: the sidecar's connections #1 `main` and #2 `hb`; STOPACK; the `observe_stop_epoch` calls; the parent-death STOP_REQ on #2, which is pending decision 16; the listener that drops queued jobs on a generation bump; `scripts/test_head_plc_waits.ps1`; and the journal registration of the three head-PLC causes, which no step's row owns. The sidecar has no PLC connection, so under `plc-sim` the link is down in practice and nothing arms. `Submit-HeadPlcOp` still answers `head_backend_refused` until step S9, and `Submit-HeadPlcLine` has no caller. No ARM, CFG, TOK, RESOLVE or ACKRESTART is sent. Decisions 16 and 17 are undecided and labelled "pending decision 16/17"; decision 15 stands as recorded. No Windows PowerShell 5.1 run has been done. The 5.1 constructs were checked by reading and by the AST checks of cases (2) and (10).
  - Risk, not measured: the lease now rides on the tick, which runs about every 50 ms while the server is idle, and on the stop-serving waits, which call `Step-HeadPlcLink` every pass. A request that runs more than 250 ms with neither a wait nor a tick sends no lease until it returns. The sidecar's lease timeout has not been checked against that.

- **Residuals, restated and not softened.**
  - ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
  - ⚠ There is no external device monitoring (EDM) and no guard interlock.
  - ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server, and the head PLC's Z limits apply only to commands that carry a valid count.
  - ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
  - ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
  - ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
  - ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. This step adds no model of a stop accepted by two of the three. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
  - ⚠ The lease, the staleness rule, the wait texts and the causes are host-side rules. They are not a safety function, and the PLC does not see the lease. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11 of `docs/HEAD-BACKEND.md`).
  - ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
  - ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
  - ⚠ While the sidecar has no PLC connection, a head-PLC cause cannot come from the PLC at all. The link-down state is then the honest state, and it is not a measurement that the PLC is unreachable.

- **Commit order.** The S8 entry and the in-place marks in `docs/HEAD-BACKEND.md` section 10 are the first commit, "SAFETY-RESIDUALS and design docs: step S8" (50d3acb). The code and the tests are the second, "step S8: the head PLC link client in PowerShell" (a9aa987). This addendum, with the S8 status line appended to `docs/HEAD-BACKEND.md` section 10, is the third, "SAFETY-RESIDUALS: step S8 addendum".

## 2026-11-03 (software, nothing fitted) - step S8b: the sidecar's PLC connections, STOPACK, the stop-epoch observer, the parent-death STOP_REQ, the queued-job listener, the head-PLC causes in the journal, and the wait tests

**What this is.** Step S8b of `docs/HEAD-BACKEND.md` section 10. It finishes the step S8 row and the list that the S8 status paragraph (2026-11-03, step S8, partial) records as not written: the sidecar's connections #1 `main` and #2 `hb`; the server's STOPACK line; the `observe_stop_epoch` calls; the parent-death STOP_REQ on #2 (pending decision 16); the listener that drops queued jobs on a generation bump; `scripts/test_head_plc_waits.ps1`; and the journal registration of the three head-PLC causes. Nothing here sends a datagram to any machine address, writes to a PLC that is not the mock, commands motion, arms anything or powers anything. The sidecar's PLC address is the one the server passes on its command line, which the server takes from the backend configuration only, and under `plc-sim` that address is loopback. Under `vendor-udp` nothing this step writes is sent. This entry is written before the code, as the standing rule requires. The commits of S8 (50d3acb, a9aa987, 4c948d5) are not rewritten.

**The measurement this step needed, taken first.** Item (d) of the brief asks for the longest gap between lease sends while a request runs for up to 5 s in the server's main loop, against the sidecar's lease timeout. It was taken on the working copy before any change, with the real `Step-HeadPlcLink`, `Test-HeadLinkLeaseDue`, `Test-HeadLinkMainThread`, `Get-HeadLinkLeaseLine` and `Get-MonoMs` loaded from `headplc.ps1` and `webui-server.ps1` by their syntax trees, and a stub socket that records each `LEASE` line. The main loop was simulated: an idle pass waits `$script:requestWaitMs` (50 ms, `webui-server.ps1:7768`), a request runs without a lease point, and the tick calls `Step-HeadPlcLink`. The run was `pwsh` 7.4.14 on Linux, twice, with the same result each time. Windows PowerShell 5.1 on the machine was not measured.

- The sidecar's lease timeout is `LEASE_TIMEOUT_S` = 1.5 s, which is `lease_timeout_ms` 1500 (`head_link_service.py:56`). The server's lease cadence is `HeadLinkLeaseMs` = 250 ms (`headplc.ps1:1532`).
- Idle passes (50 ms request wait): the largest gap between `LEASE` sends was **265 ms and 267 ms**, that is the 250 ms cadence plus one pass.
- One **5.0 s request with no lease point** (a route that does not call `Test-StopRequested`, `Wait-AxesIdle`, `Step-HeadPlcLink` or the tick): the largest gap was **5 211 ms and 5 213 ms**. That is 3.7 s over the 1.5 s lease timeout, and over the sidecar's 5 s orphan threshold (`ORPHAN_LEASE_S`, which applies while the PLC is not armed).
- The same 5.0 s request run as a stop-serving wait that calls `Step-HeadPlcLink` every 10 ms: the largest gap was **260 ms and 260 ms**, inside the timeout.

**What this means, stated and not hidden.** A main-thread request that runs longer than 1.5 s without a lease point makes the sidecar's lease stale, so the heartbeat stops (`docs/HEAD-BACKEND.md` section 7.1, condition 1). While the machine is armed, the PLC's watchdog then trips by design (section 7.2). While the machine is disarmed, a lease gap of 5 s or more makes the sidecar exit as an orphan (section 2.6 and 7.3), and the server's supervisor restarts it, within the budget of five restarts in five minutes. The lease timeout is **not** changed to hide this. Decision 4 of section 12 keeps 1500 ms until two weeks of `server.main_gap` rows exist; this measurement is a simulation on Linux, not those rows, and it is recorded here as a residual with its figure.

**What the step changes (planned; the code commit lands it).**

- `head_link_service.py`:
  - a `HeadLink(PlcLink)` subclass, built by `head_link_class(plc_link)` from the module `main()` loads. It has the main transport as #1 and the hb transport as #2, `stop=None`, `autostart_threads=False` and `external_heartbeat=True`. Its `open()` connects #1, runs the section 2.7 contract check (IF_MAGIC, IF_VERSION, LAYOUT_ID, CAPS, ACK_SEQ) and connects #2 only after that check passes; it writes no beat before the check (section 2.1).
  - a link worker thread: reconnects #1 with backoff 0.5, 1, 2 and 4 s (capped at 4 s, section 2.6); polls STATUS every 100 ms; writes one `ST` line per poll into the coalescing slot, with `age_ms`, `state`, `cause`, `epoch`, `boot`, `fault`, `fcode`, `ack_seq`, `hb_age`, `wdog`, `link` and `contract`; writes `LINK st=up|down|contract_mismatch` on each change, with `st=down` at the third missed poll (`link_lost_after_missed_polls` 3); writes `RESTART boot=<n>` when the PLC restarts, and `UNRESOLVED seq=<n> op=<name> id=none` or `UNRESOLVED seq=none` when an unconfirmed command appears or clears (section 2.3); calls `observe_stop_epoch` with each STOP_EPOCH it reads.
  - a beat thread on #2: writes HOST_HB only while `beat_conditions()` is empty (section 7.1), with one new condition, `loop_stale`, when the link worker's last pass is over 500 ms old.
  - `STOPACK fire=<n> epoch=<n>` is read and kept as the newest acknowledgement. `HeadLink.send_stop()` answers ACKNOWLEDGED **once** for it, and only when its epoch equals the STOP_EPOCH read by a fresh STATUS, STATE shows STOP_LATCHED, and the fire came after any unresolved command was issued (section 2.3). Only `resolve_stale()` calls it. `send_stop()` writes nothing and moves the generation.
  - `CFG` is handled as section 2.3 states: the seven required words (`wdog`, `vpol`, `zlo`, `zspd`, `zacc`, `rspd`, `racc`) are checked, and a line without one is `RES st=REFUSED why=bad_cfg`. A good line records the stop generation at receipt; the link worker refuses the write when the generation has moved (`RES st=DROPPED why=stop`), otherwise it runs `write_config` and answers `DONE`, or `REFUSED why=write_failed`. No CFG is sent by the server in this step.
  - the queued writer, `QueuedWriter(link, max_queue=32, max_age_s=5.0)`, is built on #1 and attached to the link's stop listeners, so the generation bumps drop its queued jobs (section 6.3, ordering as follows). Nothing reaches it from HL1 in this step, because `REQ` is still refused (below).
  - **The three generation bumps** (the nudge, HL1 `STOPPED`, and an observed STOP_EPOCH advance) go through one counter. The counter's listener first sets the link's stop generation to the new value, so no command issued before the bump can write after it, and only then runs the link's stop listeners, which drop the queued jobs. A bump never returns a verdict.
  - **Parent-death STOP_REQ on #2, pending decision 16.** When the parent dies while the PLC is armed (fresh STATUS), the sidecar writes STOP_REQ = 1 once on #2, outside the queue, then closes its sockets and exits. This is the recommended option of section 12 decision 16 (section 7.3). It is labelled "pending decision 16" in the code and here. The decision is not taken.
  - **BYE** stops the beat, queues DISARM and waits at most `BYE_FLUSH_S` (0.5 s) for it, then exits (section 7.3, step 1).
- `webui-server.ps1` and `headplc.ps1`: `Update-HeadPlcStopVerdict` sends `STOPACK fire=<seq> epoch=<n>` once, when the head verdict is ACKNOWLEDGED. The epoch is the `epoch` of the newest fresh ST; the C# outcome does not carry STOP_EPOCH, and the C# source and its pinned hash are not changed in this step (a departure, below). If no fresh ST exists, no STOPACK is sent, and resolve refuses, which is the safe direction. The send is one non-blocking HL1 line, and a failed send is HL1 loss.
- `journal_store.py`: the causes `head_plc_link_lost`, `head_plc_watchdog` and `head_plc_fault` are registered (`safe_state`, `stop`), each with its rule in `SAFE_STATE_RULES` for a row written without `data.cause` (the S8 safe-state texts). The kinds `head.plc_link` and `head.plc_fault` (section 8.4) are registered. `CLASSIFIER_VERSION` goes from 19 to 20, because the three causes add rules (section 8.1 policy). Its pins in `scripts/test_journal_store.py` move with it, with the reason beside them.
- `scripts/test_head_plc_waits.ps1` (new): the bounded route wait, `Get-HeadPlcProblem`'s causes, and the link-down, watchdog and fault safe-state paths, on stubs with a virtual clock. A 30 s stop-serving wait keeps every lease gap under 500 ms, and a wait that does not serve the stop does not. It is not run against `mock_plc_serve`, because that needs an armed PLC and the sidecar's beat, which is written in this step but has no Windows run yet. Its claim is the design's claim of section 7.2 with the stubs the brief allows.
- `scripts/test_head_plc_link.ps1`: a case for the STOPACK send.
- `head-plc/host/test_head_link_service.py`: the sidecar's tests against the mock on loopback, for the connections, the contract check, the ST and LINK lines, the beat, STOPACK, CFG, the generation listener, the parent-death write and BYE.
- `docs/HEAD-BACKEND.md`: the S8 status paragraph is marked superseded in place, with a new S8b status beside it (section 10); the section 8.4 classifier note and the section 12 decision 4 note carry the measured figure; section 12 decision 16 gets a status line.
- `docs/JOURNAL.md`: the three causes, the two kinds and the classifier version 20.

**What the step does not change.**

- `vendor-udp` stays the default. No frame it sends changes, and no golden file is added. `scripts/golden/vendor-udp-frames.txt` stays missing: this step does not touch `scripts/golden`, and `scripts/test_vendor_udp_golden.ps1` keeps failing, as the S8 addendum records.
- **`REQ` is still refused, `not_wired`.** Submitting a queued command is step S9: the translator, the site branches, and the dispatch-time BUSY and abort-hold checks of section 3.4 come with it. So the queue is built and bounded, and nothing reaches it from the wire in this step.
- **ARM is not sent and is not accepted.** The design has no HL1 verb for ARM. It is a mailbox command, carried as `REQ op=ARM` through the queue, and the PLC arm sequence that sends it is step S11. The server sends no ARM in S8b.
- **GRANT and DENY are not produced.** They answer `TOK`, the gantry token request, which is step S10. `TOK` is answered `DENY why=not_wired`, as in S7b.
- `RESOLVE` and `ACKRESTART` are not handled (S11). A restart that finds a SEQ the old sidecar left unresolved (section 2.3) belongs to S9, the step that first sends a SEQ. In S8b there is none.
- No Persian text. The three causes and the two kinds carry English titles, marked in `journal_store.py` as English until step S13, which owns the Persian strings of the head PLC. The S8 status paragraph assigns the head-PLC Persian text to S13 too.
- `docs/HEAD-PLC-GATE.json` is not touched, the verdict stays NO-GO, and nothing is written between the gate markers.
- No ARM, no CFG, no TOK, no RESOLVE and no ACKRESTART is sent by the server. The lease still carries `resetwin=0` and `armgen=0`.
- `SafetyResidual::AS_BUILT`, `smt-contract` and the C# stop leg with its SHA-256 pin are unchanged. No safety function is added. Residual 8 of `docs/HEAD-BACKEND.md` stays open: nothing here models a stop accepted by two of the three controllers.

**Departures and readings, each stated.**

1. **STOPACK's epoch comes from the newest fresh ST, not from the C# outcome.** Section 2.3 has the C# leg read STOP_EPOCH back and report it. `StopOutcome` carries no epoch, and adding one would change the C# source, which is pinned by its hash in `scripts/test_head_plc_stop_leg.ps1`. The sidecar checks the epoch against a fresh STATUS read, so a stale epoch is refused, never acknowledged.
2. **The beat's `loop_stale` condition** (500 ms since the link worker's last pass) is added to the section 7.1 conditions. It is the section 7.1 condition 2 "the link worker's loop age is under 500 ms", which the S7 skeleton did not have, because there was no link worker.
3. **`beat_conditions()` now uses the live link state.** `link_up` and `armed` are set from the link worker, not from the S7 placeholders. The S7 tests that pinned `no_link` as the only failing condition describe the S7 skeleton, and they are rewritten for the S8b state. Their expectations are narrowed, not weakened: the beat still never runs without a fresh lease, a link, an armed PLC or an open Reset window.
4. **The ST line carries the fields the PowerShell client reads and the ones the masks of section 2.3 need that the status decoder gives**: `busy`, `fault`, `fcode`, `valve_cmd`, `valve_state`, `valve_policy`, `hb_age`, `wdog`, `link`, `contract`. The per-axis `done`, `aborted` and `cv` masks and the `z` and `r` counts are not in the decoder yet, and they belong to step S9 with the count mirror. Open item.
5. **The three causes reach the journal through the safe-state row and the classifier, and the kinds are registered with no writer in this step.** The server does not yet write a `head.plc_link` or `head.plc_fault` row, so the two kinds are registrations, as section 8.4 lists them.
6. **`test_head_plc_waits.ps1` is stub-based, with a virtual clock.** The brief allows stubs, and the design's own description of that test is against `mock_plc_serve`. The stub version runs the server's functions as loaded by their syntax trees and proves the lease and cause logic. It does not prove the watchdog of a live PLC, which is residual 11.
7. **`CLASSIFIER_VERSION` is 20, not 19.** Section 8.4 and section 10 gave 19 to the S3b rules and to S12, and S3b took 19. S8b adds rules, so it is a bump under section 8.1. S12 becomes 21. That change is recorded in place in `docs/HEAD-BACKEND.md`.
8. **The PowerShell parts run under pwsh 7.4.14 only, in this environment.** Windows PowerShell 5.1 is not available here, so the 5.1 constructs are checked by reading and by the AST checks of the test files, and the entry says so.

**Decisions.** Decision 16 is not decided. The parent-death STOP_REQ on #2 is written as its recommended option and labelled "pending decision 16" in `head_link_service.py`, in `headplc.ps1` where the STOPACK is sent, and in `webui-server.ps1`. Decision 17 is not needed by this step and is not decided. Decision 15 stands as recorded in its entry of 2026-11-03.

**Residuals, restated and not softened.**

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server, and the head PLC's Z limits apply only to commands that carry a valid count.
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. This step adds no model of a stop accepted by two of the three. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
- ⚠ The lease, the staleness rule, the wait texts and the causes are host-side rules. They are not a safety function, and the PLC does not see the lease. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11 of `docs/HEAD-BACKEND.md`).
- ⚠ **The lease can be stale for 5.2 s.** A main-thread request with no lease point, of 5.0 s, leaves a gap of 5 211 to 5 213 ms between lease sends, against a lease timeout of 1 500 ms (measured above). While armed, the heartbeat stops and the PLC's watchdog trips by design. While disarmed, a gap of 5 s or more makes the sidecar exit as an orphan, and the supervisor restarts it, within its budget of five restarts in five minutes. A route that holds the main thread for a long time, without serving the stop, is the cause. Open: which routes do so, and whether they should serve the stop (step S8b does not change them).
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
- ⚠ The parent-death STOP_REQ is an extra beside watchdog starvation, and it is written only while the PLC is armed. It is pending decision 16, not decided, and it does not reach the PLC if #2 is down and cannot reconnect in time.
- ⚠ While the sidecar has no PLC connection, a head-PLC cause cannot come from the PLC at all. In S8b the sidecar has connections, so a cause can now come from the PLC under `plc-sim` against the mock. On the machine nothing is connected, and the link-down state is the honest state there.

**Checks the step is written to pass.** `head-plc/host/test_head_link_service.py` (its S8b cases), `scripts/test_head_plc_link.ps1` (its S8b case for STOPACK), `scripts/test_head_plc_waits.ps1` (new), `scripts/test_journal_store.py` (the pins at version 20, and the three causes and two kinds), `scripts/test_head_backend_isolation.ps1` and `scripts/test_supervision.ps1` (unchanged expectations), `scripts/test_head_plc_stop_core.ps1`, `scripts/test_head_plc_stop_leg.ps1`, `scripts/test_head_plc_door.ps1`, `scripts/test_stop_legs_vendor.ps1`, and `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py"`. The full `scripts/run_ps_tests.ps1` is run under pwsh 7.4.14 in this environment, and its one known failure (the missing vendor golden) is reported as it is. Windows PowerShell 5.1 is not available here.

**Commit order.** This entry and the in-place marks in `docs/HEAD-BACKEND.md` section 10 and section 12, and in `docs/JOURNAL.md`, are the first commit, "SAFETY-RESIDUALS and design docs: step S8b". The code and the tests are the second, "step S8b: the head PLC sidecar connections and the wait tests". Any addendum that records what the tests showed is a third commit, as in S8.

## 2026-11-03 (software, nothing fitted) - step S8b addendum: what the full suite showed, and four departures the entry does not state

**What the full suite showed.** `scripts/run_ps_tests.ps1` under pwsh 7.4.14, one run, first time through: 62 files passed and 3 failed. The three were `scripts/test_cycle_data.ps1`, `scripts/test_run_page.mjs` and `scripts/test_vendor_udp_golden.ps1`. The last is the known failure: the vendor golden file must stay missing until it is captured, and nothing here creates it.

- `scripts/test_cycle_data.ps1` pinned `CLASSIFIER_VERSION = 19`. It is pinned to 20, with a comment saying why, as S3b did. The S8b entry's "Checks the step is written to pass" named only `scripts/test_journal_store.py` for the pins, and this second pin was missed. The rerun passes 208 checks.
- `scripts/test_run_page.mjs` scans `webui-server.ps1` for every stop cause and requires Persian words on the run card for each, not the unknown-code line. The three head-PLC causes are new to that scan, and `webui/index.html` had no words for them. Three entries are added to `PRD_WHY_FA`, one per cause, each saying that the stop is a software stop and that the head PLC's state is not known from the page. Nothing in them claims a safety function. The rerun passes 423 checks.
- After those two edits, the other tests that read `webui/index.html` or the run and stop pages were rerun on their own and all pass: the ten `.mjs` page tests, and `test_board_send`, `test_stop_legs_vendor`, `test_stop_during_homing`, `test_stop_core`, `test_interlocks`, `test_launcher_journal`, `test_run_busy_allowlist`, `test_setup_status`, `test_head_backend_resolve` and `test_cycle_http`. The full suite was not run a second time.

**The journal's one failing check is still there.** `scripts/test_journal_store.py` has one failing check, the refusal text of `webui-server.ps1` that no classifier rule matches ("every refusal message classifies to a cause other than refusal_other"). It is carried over from step S3b (item 9 of its entry), and it is not changed here. Choosing its cause is a classifier change, which the owner decides.

**Four departures that the S8b entry does not state.**

1. **`BEAT_FAIL_DOWN = 3`.** Three failed `HOST_HB` writes in a row take the link down, so the sidecar reconnects #2. The entry does not mention this threshold. ⚠ The beat's failures are counted, and the link is taken down on the third in a row, so a PLC that stops answering the beat is not reported until then.
2. **An event with no server connected is dropped and counted.** `emit_ordered` drops a reply or an event when no server is connected, and counts it as `emit_no_client`. The next ST carries the state, so nothing is lost that the ST does not carry. ⚠ A reply to a request made while no server is connected is dropped, and the sidecar does not hold it for a later connection.
3. **`send_stop` has no caller until step S11.** The ACK-once logic is written and unit-tested, and `RESOLVE` is not handled in S8b, so no path in this step acknowledges a stop. Its generation bump is a **fourth** source, `stop`, beside the nudge, HL1 `STOPPED` and the observed STOP_EPOCH. The entry lists three. ⚠ An ACKNOWLEDGED from `send_stop` says the latch was read; it does not say that an axis stopped (residual 11 of `docs/HEAD-BACKEND.md`). Not a safety function.
4. **The stop-serving wait with the PLC silent.** `scripts/test_head_plc_waits.ps1` (stub-based, virtual clock) measures a stop-serving wait of 30 s with 120 leases and a largest gap of 250 ms between them. Its silent-PLC case has a largest gap of 30 000 ms. That case is recorded as a residual, not a pass. ⚠ The stub test does not prove the watchdog of a live PLC (item 6 of the S8b entry, residual 11).

**Residuals, restated and not softened.** Single-channel E-stop that needs a person, no external device monitoring, no guard interlock, racking undetected, and the three-controller stop gap (`docs/HEAD-BACKEND.md` residual 8) are all unchanged. Decision 16 is not decided; the parent-death STOP_REQ is still labelled "pending decision 16".

**Commits.** Commit 2, "step S8b: the head PLC sidecar connections and the wait tests", holds the code, the tests, `webui/index.html` (the three words), `scripts/test_cycle_data.ps1` (the pin) and `docs/JOURNAL.md` (the watchdog row). This addendum is commit 3, as in S8.

## 2026-11-03 (software, nothing fitted) - step S9: the head PLC translator, the site branches and the sidecar's dispatch checks

**What this step writes.** Step S9 of `docs/HEAD-BACKEND.md` section 10, as its row states it, under `plc-sim` and `plc-bench` only. Nothing reaches any machine address. Every test writes to the mock PLC on loopback, or to no PLC at all.

- **`head_link_service.py` (the sidecar).** `REQ` stops being refused as `not_wired`. An accepted `REQ` is queued on the link's queued writer, and its progress is answered as `RES` lines. Before a command is written, the link refuses it, with `REFUSED why=…`, when:
  - an axis in its mask is one of the parked R8 axes (`why=r8`, below);
  - an axis in its mask is BUSY in AXIS_BUSY_MASK (`why=busy`);
  - an axis in its mask has ABORTED set, inside `plc.abort_hold_ms` of an observed STOP_EPOCH advance (`why=abort_hold`);
  - the command is a MOVE, or a VALVE_SET that turns a valve on, while the lease is stale (`why=lease`);
  - a SEQ is written but not consumed after a restart (`why=unresolved`);
  - the command is a Z-down move, which needs the gantry token that step S10 adds (`why=token`).

  A queued command whose stop generation has moved is `DROPPED why=stop` (the queued writer's own rule, §3.4). The sidecar never emits `DONE`: the server derives DONE from ST (the ticket DONE rule, below).
- **`ST` carries the fields that section 2.3 lists and step S8b left out:** per-axis `done`, `aborted` and `cv` masks (bit a = axis a), and the `z` and `r` counts (eight each, PLC counts, signed). This is the count mirror that step S12 consumes.
- **`headplc.ps1` (the translator).** `ConvertTo-HeadPlcRequest` (a typed op to one `REQ` line) and `ConvertFrom-HeadFrame` (a vendor frame to a typed op, or a documented refusal, used for verification only and never at run time). `ConvertTo-HeadPlcCount` and `ConvertFrom-HeadPlcCount` (§4.1 readback conversion, AwayFromZero). `Test-HeadPlcWindow` (INTERFACE 7.2, §3.2). The ticket DONE rule: DONE only when the ticket's SEQ is at or below DONE_SEQ by serial compare, the axis DONE bit is set, and ABORTED is clear. The masked VALVE_SET builder (`mask = 1 << (n-1)`, `value = on ? mask : 0`) and the one-shot all-valves request over the effective nozzles `1..min(nozzle_count, 8)`. The R8 parking test for nozzles 5 and 7 (decision 17, option A, recommended, labelled "pending decision 17"). The pending beliefs: a pending Z is believed at the deeper of its old and target heights; a pending valve-ON counts as ON from submit; a pending valve-OFF keeps the nozzle counted ON until VALVE_STATE reads 0. `Submit-HeadPlcOp` answers `head_backend_refused` under `vendor-udp` as before, and under `plc-sim` and `plc-bench` builds the `REQ` and submits it through `Submit-HeadPlcLine`.
- **`webui-server.ps1` (the site branches, §3.3).** Behind the inline backend test, and only under `plc-sim` and `plc-bench`:
  - site 5, `Send-VacuumFrame`, becomes one masked `VALVE_SET`;
  - site 5a, the all-valves route, becomes one `VALVE_SET` over the effective mask, and `machineState.last` names the effective count;
  - site 6, `Move-NozzleR`, becomes a `MOVE_REL` on axis 8+(n-1), refused with `nozzle_r8_parked` on nozzles 5 and 7;
  - site 4, `Move-NozzleZ`, becomes a `MOVE_ABS` on a known Z or a bounded up `MOVE_REL` on an unknown Z, with the window and scale checks and the pending-Z belief. A Z-down move is refused with `gantry_token` until step S10;
  - site 7, `Start-BlowPair`, is refused with `head_plc_no_blow` before anything is sent.

  Sites 1, 2 and 3 (the Invoke-HeadInit sequence) and site 10 (the lamp) are not in this step's branches: S11 owns site 1 and 3, and S13 owns the lamp. Site 2 is open, see below.

**What this step does not change.**
- `vendor-udp` is the default and is byte-identical: the same frames, in the same order. Every new branch sits behind `-cne 'vendor-udp'`, and `scripts/test_cycle_guards.ps1`'s 22 datagrams are unchanged.
- No motion is commanded, no PLC is written to by anything but the mock, and `docs/HEAD-PLC-GATE.json` is not touched. The verdict stays NO-GO.
- Decision 16 is not decided. The parent-death STOP_REQ and the STOPACK path keep their S8b text. Decision 17 is implemented as its recommended option A, labelled "pending decision 17" in the code, and is not decided by this step.
- The head PLC's Z-down path stays closed until S10. Before S10 a Z-down move under `plc` is refused by the sidecar with `why=token`, as well as by the vendor gate `Get-NozzleZMoveRefusal`. The vendor gate is the only Z-down check that existed before this step, so the sidecar's refusal is an added, fail-closed layer, not a replacement for it.
- No lease, staleness or cause rule is changed, and no journal kind is added. The `head.plc_ticket` kind keeps no owner step (open).

**Departures, stated before the code.**
1. A Z-down move is refused at the sidecar with `why=token` until the gantry token exists (S10). §3.4 names `why=token` only for a Z REQ while G is held or a `TOK` is pending. Under S9 no G exists, so the refusal is a fail-closed reading, and it is this step's own.
2. R axes 12 and 14 (nozzles 5 and 7) are refused with `why=r8` on the sidecar. §3.4 names the identifier only for the Z axes 4 and 6 and for SET_COUNT. The parking choice of decision 17 is the reason for the R axes, and `why=r8` is the identifier the design already uses for the parked nozzles.
3. The sidecar's dispatch checks run inside the queued writer's worker, in the link's `send_command`, immediately before the write. They do not run at receipt. A command can therefore wait in the queue (max 5.0 s) and then be refused, which is the design's intent in §3.4 ("re-checks each item ... immediately before writing it").

**Not done in this step, and the step that owns each.** The restart classification of a SEQ left unresolved (the consumed and written-not-consumed cases of §2.3, with `RESTART lost=` and the `head.plc_ticket` journal row) is open, owned by no step yet, and the sidecar still sends only `RESTART boot=` and `UNRESOLVED`. Site 2 (the vacuum-off inside Invoke-HeadInit) is open until S11, which owns Invoke-HeadInitPlc. Gantry-token refusals other than the Z-down refusal of departure 1 are S10's. Any part that is not written when the step ends is named in its status paragraph in `docs/HEAD-BACKEND.md` section 10, and the addendum of this entry records what the tests showed.

**Residuals, restated and not softened.** The bullets below are the residual list of step S8b, copied as they stand. This step adds no residual beyond the list. Under `plc` the sidecar refuses every Z-down move until S10, so no nozzle is lowered under `plc-sim` or `plc-bench` before S10. That refusal is a host-side rule, not a safety function, and the residual list below stands.

- ⚠ The E-stop is single-channel and needs a person. It is installed and cuts the motor power path, and nothing stops this machine automatically except software that may itself have failed. Its state is mapped to no controller input, so a press is not recorded, and `STOP_CAUSE` has no E-stop value.
- ⚠ There is no external device monitoring (EDM) and no guard interlock.
- ⚠ No controller or drive enforces a travel limit. The gantry's soft limits live only in this server, and the head PLC's Z limits apply only to commands that carry a valid count.
- ⚠ Y1 and Y2 racking is undetected on every topology described in this repo.
- ⚠ The vendor boards acknowledge nothing. "Sent" means "left this PC".
- ⚠ The effect of 106r on a Z lift is unproven, and its warning stays in every stop text.
- ⚠ A stop must reach three controllers over three links. Only the E-stop is known to reach all three. The arm gate and the admission check are per command, not per link. This step adds no model of a stop accepted by two of the three. Residual 8 of `docs/HEAD-BACKEND.md` stays open.
- ⚠ The lease, the staleness rule, the wait texts and the causes are host-side rules. They are not a safety function, and the PLC does not see the lease. A watchdog trip on the PLC is the designed stop when the beat stops, and that is unproven until G6 (residual 11 of `docs/HEAD-BACKEND.md`).
- ⚠ **The lease can be stale for 5.2 s.** A main-thread request with no lease point, of 5.0 s, leaves a gap of 5 211 to 5 213 ms between lease sends, against a lease timeout of 1 500 ms (measured above). While armed, the heartbeat stops and the PLC's watchdog trips by design. While disarmed, a gap of 5 s or more makes the sidecar exit as an orphan, and the supervisor restarts it, within its budget of five restarts in five minutes. A route that holds the main thread for a long time, without serving the stop, is the cause. Open: which routes do so, and whether they should serve the stop (step S8b does not change them).
- ⚠ The head PLC is an uncertified device with opaque firmware and unknown retention, and its Ethernet writes are unauthenticated.
- ⚠ A verdict of ACKNOWLEDGED shows that the PLC latched the stop and consumed STOP_REQ. It does not show that the axes stopped.
- ⚠ The parent-death STOP_REQ is an extra beside watchdog starvation, and it is written only while the PLC is armed. It is pending decision 16, not decided, and it does not reach the PLC if #2 is down and cannot reconnect in time.
- ⚠ While the sidecar has no PLC connection, a head-PLC cause cannot come from the PLC at all. In S8b the sidecar has connections, so a cause can now come from the PLC under `plc-sim` against the mock. On the machine nothing is connected, and the link-down state is the honest state there.

**Checks the step is written to pass.** `head-plc/host/test_head_link_service.py` (its S9 cases: the REQ answers, each dispatch refusal, DROPPED on a stop, the ST masks and counts), `scripts/test_head_plc_translate.ps1` (extended from its S3 guard assertion: the conversions, the window, the count readback with unequal scales, the DONE rule, the masks, the beliefs, the R8 parking, and the vendor refusal of `Submit-HeadPlcOp`), `scripts/test_head_backend_isolation.ps1` (the call list gains the S9 calls), `scripts/test_head_backend_resolve.ps1` and `scripts/test_cycle_guards.ps1` (unchanged expectations), `python3 -I -m unittest discover -s head-plc/host -p "test_head_*.py"`, and the full `scripts/run_ps_tests.ps1` under pwsh 7.4.14. Windows PowerShell 5.1 is not available in this environment, so its constructs are checked by reading and by the syntax-tree tests.

**Commit order.** This entry, the in-place marks in `docs/HEAD-BACKEND.md` (section 3.1, section 9.3, section 10 and decision 17 of section 12) and the note in `head-plc/INTERFACE.md` section 4.8 are the first commit, "SAFETY-RESIDUALS and design docs: step S9". The code and the tests are the second, "step S9: head PLC translator, site branches, dispatch checks". Any addendum that records what the tests showed, or a departure found after the code, is a third commit, as in S8.
