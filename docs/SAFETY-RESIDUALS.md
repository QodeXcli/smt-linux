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


## 2026-10-05 — the `ZMC` motion path exists in software, and three residuals are now *enforced* rather than only described

**No hardware change.** This entry records a **software** change on a motion path, which the
standing rule at the bottom of this page covers: a `⚠` note may be rewritten only to track a
confirmed hardware change recorded here first, and **nothing below softens or drops one**.
`SafetyResidual::AS_BUILT` is unchanged: single-channel safety wiring, no external device
monitoring, no guard interlock, and an E-stop that needs a person.

### What was added

`smt_link::zmc` — the host side of the third link, the `ZMC304X-1` that owns X / Y1 / Y2 since
the 2026-09-26 split (fifth entry above). It carries the ZBasic command grammar, the pulse
scale, a simulated controller, and the gantry as *X with Y1/Y2 as a commanded pair*.
`smt_link::stop` fans one stop out to all three controllers.

### What is now enforced in code, not only written down

Four facts about this machine used to live only in prose. Each is now a **refusal** with a
name, evaluated before anything can be commanded:

| the fact | where it was | what refuses now |
|---|---|---|
| `100 pulses/mm` belongs to drives that are not fitted, and has never been checked with a rule | `CLAUDE.md`, `HARDWARE-FINDINGS.md` §8.3 | `LiveRefusal::ScaleNotMeasured`; `PulseScale::is_authoritative` is `false` for anything but `MeasuredWithRule` |
| which `ZMC` axis is X / Y1 / Y2 is **assumed**, and §3d records the cables were cut and the bundles unlabelled | `MOTION-CONTROLLER-SELECTION.md` §14 | `LiveRefusal::AxisMapNotConfirmed`; `AxisMapProvenance` has no default that counts as confirmed |
| `P1-44`/`P1-45` must be **byte-identical** on `Y1` and `Y2`, because nothing detects racking | `CLAUDE.md`, §3 | `LiveRefusal::YGearsNotProvenIdentical` — and an **unread** gear is not "equal", it is unknown |
| the residuals need a named operator's acknowledgement before production | `smt_contract::safety_state` | `LiveRefusal::ResidualsNotAcknowledged`, over `SafetyResidual::AS_BUILT` |

A fifth is new and arithmetic: `LiveRefusal::PulseRateExceeded`, which compares the requested
feed against the wired pulse port (500 kpps on the low-speed differential port, 10 Mpps on the
high-speed one, §11.2). It is the one speed ceiling this software can actually check.

**There is no `force`.** `LivePermit::issue` returns *every* unmet precondition, not the first,
and a `LivePermit` cannot be constructed outside its own module. `Gantry::dry_run` needs no
permit because it commands nothing.

### ⚠⚠ Three residuals this code describes and cannot remove

1. **Racking is undetected.** `RackingWatch::NotFitted` is what the gantry reports, and the
   `check_racking` path returns `Ok(())` **without claiming the gantry is straight** — the
   comment there says so explicitly, because "no racking detected" on a machine with no
   encoder is the precise false reassurance this page exists to prevent. The Delta's
   `OA`/`OB`/`OZ` into the `ZMC`'s `EA±`/`EB±`/`EZ±` would change it (§11.2); nothing is
   wired and no threshold is chosen.
2. **Travel limits.** `Gantry::configure` replaces the `±200,000,000` the controller was found
   holding with the real envelope. ⚠ A soft limit is enforced by the controller, while the
   controller is running. `NoControllerSideTravelLimit` stands: `P2-15`/`P2-16`/`P2-17` are `0`
   on the drive under test and the `ZMC`'s 24 inputs read nothing yet, so **no hardware limit
   is wired at either end of the chain**.
3. **A stop is three messages over three networks.** `smt_link::stop::fan_out` attempts every
   target whatever any one of them does — a `?` on the first link would leave the other two
   running — and `StopFanout::accepted_count` makes "accepted by two of three" representable,
   which is the gap `CLAUDE.md` named. ⚠⚠ What it cannot do is stop a controller it cannot
   reach. A failed send is recorded as **unknown**, never as "did not stop", and the operator
   line it produces names what may still be moving and ends in *use the E-stop*. The E-stop
   reaches all three because it is not a message.

### ⚠ And one thing the dry run must not be mistaken for

`Gantry::assume_homed_for_dry_run` lets a dry run declare where it starts, because no `DATUM`
mode is configured on this machine yet and nothing moves in a simulator. It is **refused in
`MotionMode::Live`** (`GantryError::LiveRequiresRealHoming`): on the real machine the origin is
the fact every soft limit and every taught coordinate is measured from. It is not a way to skip
homing, and there is no other.

Homing itself — including the **initial stop position** and the homing speeds — is this
project's problem now, per §11.5: the vendor's `ok`-handshake parameter push
(`docs/udp-protocol.md` §10.37) targeted the board that no longer moves the gantry.
`Gantry::home` implements it and refuses, rather than guesses, when no `DATUM` mode is chosen.

### What changed in the register

Nothing. `SafetyResidual::AS_BUILT` is unchanged.


## 2026-10-05 (later) — `ATYPE = 7` is understood, and the switch-limit path exists in software

**No hardware change.** `SafetyResidual::AS_BUILT` is unchanged: single-channel safety wiring,
no external device monitoring, no guard interlock, and an E-stop that needs a person. Nothing
below softens or drops a `⚠`; two of them get *less* soft, and one open question closes.

### ✓✓ The axis-type question is answered, and the answer is the good one

`docs/HARDWARE-FINDINGS.md` §15.6 recorded `ATYPE = 7` as **"reported as read, not as
understood"**, with the hazard stated plainly: an `ATYPE` selecting the wrong pulse format moves
a motor in a way nobody predicted. Checked against Zmotion's own published documentation:

**`7` = pulse + direction output, with the `EZ` (Z-phase index) input.**

So the pulse format is correct for a Delta in `PT` mode (`P1-01 = 0`, `P1-00 = 2`), and the
hazard §15.6 named does not apply to this value. ✓ That also closes **§15.7's conditional**:
Z-signal homing requires `ATYPE` `4` or `7`, so the index-pulse homing §15.7 hoped for is
available on this machine's as-found configuration rather than hypothetical.

⚠ **Provenance, because it decides how much weight this carries.** The value table came from
Zmotion's published documentation reached through search; the vendor's site is unreachable from
this environment, and the manual the owner sent on 2026-10-05 was a **different ZBasic** — a
1987 Zedcor BASIC compiler, a name collision with no motion content. So this is better than a
gloss and weaker than a citation, and the mitigation stands unchanged: `ZmcCommand::render` is
public and total, and the transcript is diffed against `ZDevelop`'s own terminal before the
first live command.

`AxisType` is now a typed enum and `Gantry::configure` **reads** `ATYPE` and refuses an axis
that is not a pulse type (`GantryError::WrongAxisType`), before any move. It never writes it:
`ATYPE` is how the machine is wired, not a preference.

### ✓ The switch-limit path now exists in software — and says so when it is empty

`FWD_IN` / `REV_IN` / `DATUM_IN` are what make the `ZMC` enforce a travel limit from a switch.
`docs/HARDWARE-FINDINGS.md` §11.5 said *the switches must reach the `ZMC`'s inputs and something
must act on them*; setting these is the "something", and `Gantry::configure` sets them.

⚠⚠ **`NoControllerSideTravelLimit` is unchanged.** Nothing is wired. `LimitInputs::NotWired` is
the machine today, and `configure` then writes **no** input at all rather than pointing one at
an input that carries nothing — a limit that reads as configured and enforces nothing is worse
than an unset one, and the dry-run report prints the state in full:

> ⚠ travel limits: NOT WIRED — the controller enforces no switch limit, and the drive's own
> P2-15/16/17 are 0, so no hardware travel limit exists at either end of the chain

### ⚠⚠ Two homing refusals, one of which is a real hazard

Both are checked **before the first `DATUM`**, not after one fails:

1. `HomingNeedsIndexInput` — the configured mode reads the `Z` signal and the axis's `ATYPE`
   cannot see one. The axis would search for a signal that does not exist.
2. `HomingNeedsDatumSwitch` — the configured mode runs to a datum switch first and **no input
   carries one**. This is the dangerous one: a switch-then-index home with no switch wired runs
   the axis at full `SPEED` toward the end of its travel, and nothing on this machine stops it.
   Refused, with both `Y` couplings irrelevant to the point — it is true of `X` alone.

A `DatumMode` this project does not name answers `false` to both questions. "Unknown" must not
become "needs nothing", so an unnamed mode is reported rather than validated.

### ✓ The stop verb, confirmed and narrowed

`CANCEL` and `RAPIDSTOP` share four modes. `RAPIDSTOP(2)` — cancel current **and** buffered
motion, decelerating — is what this software sends, and it applies to every axis without a
`BASE`, which is the property that matters: a stop must not depend on which axis was most
recently selected.

⚠ Mode `3` interrupts the pulse train with **no deceleration**. It is named in `StopMode` so the
distinction is on the record and is deliberately not what `Gantry::stop` sends: cutting pulses
mid-move on a servo-driven gantry abandons the ramp, and the mechanics absorb it.

### What changed in the register

Nothing. `SafetyResidual::AS_BUILT` is unchanged.


## 2026-10-05 (third) — the motion DLL is 32-bit, which puts a process boundary on the stop path if mishandled

**No hardware change.** `SafetyResidual::AS_BUILT` is unchanged. This entry exists because a
build-architecture decision has reached into the one path that must not grow failure modes.

The owner supplied `zmotion.dll` (`3.7.9.89`). It is **`PE32` / `i386` — 32-bit**
(`docs/zmotion-dll-findings.md`). `CLAUDE.md` also commits this project to binding the
Hikvision MVS C SDK and the Halcon C++ API, both of which ship 64-bit on Windows. **One
process cannot load a 32-bit motion DLL and a 64-bit vision library.**

⚠⚠ **The route to avoid, named now rather than after someone takes it.** The obvious
workaround is a 32-bit helper process holding the motion DLL, talking to the 64-bit host over a
local socket. That puts a **process boundary and an IPC hop on the path a stop travels** — and
`CLAUDE.md` already records that a stop must reach three independent controllers over three
independent links, with only the E-stop reaching all three. A fourth hop, inside the host, is a
fourth thing that can fail to be reached, and `smt_link::stop` would have to model it.

✓ **The route to prefer:** obtain the **64-bit** `zmotion.dll`. Zmotion ships one — the Linux
SDK this project already downloaded is 64-bit. It keeps motion, vision and the stop path in one
process, and it is a download rather than an architecture.

⛔ **Rejected:** a 32-bit host throughout. It would decide the vision architecture from a DLL
choice, which is the wrong way round, and Halcon's 32-bit line is long retired.

### ⛔ And the binding is still not written, which is the correct outcome

The DLL's export table confirms `ZMC_OpenEth`, `ZMC_Close`, `ZMC_DirectCommand` and
`ZMC_SetTimeOut` exist. It carries **no type information whatsoever**: of 232 `ZMC_*` exports,
none is C++-mangled (so no parameter types are encoded) and none carries a `__stdcall` `@N`
suffix (so not even the argument byte count is recoverable), and there is no `.pdb` reference.

`docs/MOTION-CONTROLLER-SELECTION.md` §14's rule was written before the file arrived and the
file is exactly the case it described: **the headers, or nothing.** A wrong signature on
`ZMC_DirectCommand` does not fail cleanly — it corrupts the stack of the call that commands a
gantry, on a machine whose only automatic stop is a person's hand on the E-stop.

⚠ One export deserves a standing note: `ZMC_ExecuteNoAck`. It is **never** to be used for a
stop. A stop that is not acknowledged is not a stop, and `smt_link::stop` records a failed send
as *unknown* precisely so that distinction survives.

### What changed in the register

Nothing. `SafetyResidual::AS_BUILT` is unchanged.

## 2026-10-05 (fourth) — the FFI binding exists, in one crate, with `unsafe` nowhere else

The owner supplied <https://github.com/lejoyke/ZMotionSDK> (head `dcc2929`, 2025-12-15) with
*"take whatever you need from here"*. It closes both blockers the entry above raised, and the
binding this project had refused to write is now written.

### ✓ What closed

| blocker (2026-10-05, third entry) | closed by |
|---|---|
| the DLL is 32-bit, and cannot share a process with 64-bit vision libraries | `src/ZMotionSDK/dll/` carries **64-bit** `zauxdll.dll` (`2.1.1.0`) and `zmotion.dll` (`4.8.6.62`) — both `PE32+ x86-64` |
| no type information: 232 exports, none mangled, none `@N`-decorated, no `.pdb` | `src/ZMotionSDK/Zmcaux.cs` is a **transcription of `zmcaux.h`** — its own header block names the file and carries the header's revision history from 2013 — with 327 declared signatures |

✓ The preferred route named in the entry above is the one that was taken: **64-bit throughout,
one process, no IPC hop on the stop path.** The rejected 32-bit host and the 32-bit helper
process are both off the table, and `smt-zmc-ffi` refuses at compile time to build for a
32-bit Windows target so nobody arrives there by accident.

### ⚠ The provenance, stated precisely — a transcription is not the header

`docs/MOTION-CONTROLLER-SELECTION.md` §14's rule stands as written: **"Do not reconstruct
signatures from `nm`. The headers, or nothing."** What arrived is neither of those two things.
It is a third thing, and it is much closer to the first: a C# `[DllImport]` file authored by
someone who had `zmcaux.h`, carrying that header's own comment block. The residual risk is a
marshalling attribute that is wrong in C# and silently wrong here.

Three choices shrink it to as close to nothing as this project can get without the header, and
all three are enforced in code rather than promised in prose:

1. **Four functions are declared, not 327.** `ZAux_OpenEth`, `ZAux_Close`,
   `ZAux_DirectCommand`, `ZAux_SetTimeOut`. Everything `smt_link::zmc` asks a controller to do
   is one ZBasic string and one reply, so the typed surface is a handle, two `char*` and a
   length. ⚠ In particular there is **no numeric out-parameter anywhere in the binding**:
   `ZAux_Direct_GetParam`'s `ref float` is the one declaration whose width this project would
   be guessing at, and it is not used — parameters are read with `?PARAM(axis)` and parsed
   from text.
2. **All four names were checked against the shipped 64-bit binary's export table**, and all
   four are present, undecorated. On x86-64 Windows there is one calling convention, so the
   C# `CallingConvention.StdCall` and the binding's `extern "C"` are the same ABI.
3. **`ZMC_ExecuteNoAck` is not declared.** The standing note from the entry above — that it is
   never to be used for a stop — is now enforced by absence: it cannot be reached from this
   workspace.

### ⚠⚠ `unsafe` exists in this workspace for the first time, and in exactly one place

The workspace sets `unsafe_code = "forbid"`. `smt-zmc-ffi/Cargo.toml` reproduces every other
workspace lint and overrides that one, adding `unsafe_op_in_unsafe_fn = "deny"`. The whole
`unsafe` surface of this project is four `extern` declarations and five call sites, each with
a `// SAFETY:` comment stating what is live and for how long. `cargo clippy --workspace` still
forbids `unsafe` in every other crate, and a reviewer auditing the FFI reads one directory.

### ⚠ What the new live command does, and what it refuses to do

`smt zmc-probe` opens the real library and sends **only queries** — `?*VERSION` and fifteen
parameters on each of four axes. A test asserts over the whole transcript that nothing it
sends is motive.

⚠ That is a still *host*, not a still machine. A controller already running a stored `BAS`
program is moving regardless of what this host sends, and the probe cannot see that.

⚠ **A console is a socket, not an authorisation.** No live-motion subcommand was added, and
that is deliberate rather than unfinished: `LivePermit` gates motion on a measured pulses/mm,
a confirmed axis map, Y gears proven identical and a named operator's acknowledgement, and
`CLAUDE.md` records that the scale is unmeasured and racking undetected. A live-motion
command added today would refuse on every run. The probe answers the questions those
preconditions are waiting on; it does not bypass them.

⚠ A non-zero return from `ZMC_DirectCommand` becomes `ZmcConsoleError::LinkFailed`, whose
documented meaning is **"the command may or may not have run"**. For a move that means the
position is unknown, not unchanged. Nothing in the binding converts a failed send into "it did
not move", and the gantry's stop travels over this same socket — a stop that cannot be sent is
recorded as unknown by `smt_link::stop`, which tells the operator to use the E-stop.

⚠ The DLL is not vendored into this repository: the ZMotionSDK repository carries no licence
file. The operator places a 64-bit `zmotion.dll` beside the executable — see
`docs/zmc-ffi.md`.

> ⚠ **Corrected 2026-10-05 (fifth).** The two paragraphs above were written while the binding
> went through `zauxdll`, and said `ZAux_DirectCommand` and *"places `zauxdll.dll` and
> `zmotion.dll`"*. The binding was then rewritten against `zmotion.h` itself and calls
> `ZMC_DirectCommand`; only `zmotion.dll` is needed. The names are corrected in place rather
> than left standing, for the same reason this document gives for the E-stop notes on
> 2026-09-07: an operator who installs the wrong file and gets a working-looking refusal has
> been taught to discount the warning. Nothing is softened — the claim is still that a failed
> send means *may or may not have run*.

### What changed in the register

Nothing. `SafetyResidual::AS_BUILT` is unchanged: single-channel safety wiring, no external
device monitoring, no guard interlock, and the E-stop needs a person.

---

## 2026-10-05 (fifth) — the camera binding exists, and the one thing it refuses to guess

`docs/hikvision-sdk-findings.md` carried the blocker: `libMvCameraControl.so.4.8.2.1` exports
all 308 entry points this project needs and is **stripped** — names, no types — and the `.NET`
wrappers that came with it are excluded by `CLAUDE.md`'s *Adaptations* rule. Under
`docs/MOTION-CONTROLLER-SELECTION.md` §14, *"the headers, or nothing"*, no binding could be
written. The owner then supplied `MvCameraControl.h`, `CameraParams.h`, `PixelType.h`,
`MvErrorDefine.h`, `MvISPErrorDefine.h`, `ObsoleteCamParams.h` and `MvObsoleteInterfaces.h`.

`smt-mvs-ffi` is the binding, and `smt mvs-probe` is its read-only command.

### ✓ What closed

| blocker | closed by |
|---|---|
| no signatures | `MvCameraControl.h`, 3554 lines, `extern "C"` at line 62 — every declaration carries its line number |
| no struct layouts | `CameraParams.h` — `MV_FRAME_OUT`, `MV_CC_DEVICE_INFO_LIST`, `MV_SAVE_IMAGE_PARAM_EX3` |
| no error meanings | `MvErrorDefine.h` — the codes `error::describe_code` reports from |
| the Windows x64 `.lib` this project asked for | **not needed**: `kind = "raw-dylib"` builds the import table from the declarations, so the `MvCameraControl.dll` the MVS installer already placed on the machine is enough |
| a JPEG encoder dependency | **not needed**: `MV_CC_SaveImageEx3` encodes into a caller-owned buffer, and the SDK's encoder already knows every Bayer and packed-colour format its own cameras produce |

✓ The nine struct-layout checks are **not** behind the Windows `cfg`. A layout needs no
library to link against, so they run on this workspace's Linux CI, and each expected size is
arithmetic over the header written out in the test so a reviewer checks it against the header
rather than against whatever the compiler produced.

### ⚠⚠ The refusal that matters: which camera is which is never guessed

This machine's two cameras point in **opposite directions** — one down at the board reading
fiducials, one up at the nozzle reading the part. A placement correction derived from the
wrong one is inverted, and **nothing downstream would refuse it**: both pictures are
well-formed, both pixel scales are plausible, every proof is produced, and the gantry simply
places parts in mirrored error.

So a pane is bound to a **serial number** and to nothing else. There is no default, no
fallback to enumeration order (which is not stable across a reboot), and no "if there is only
one camera it must be the top one" — even a single camera's direction is not derivable. An
unset pane reports that it is unset and lists the serials it can see; `smt mvs-probe` prints
them, and one serial on both panes is reported as a mistake, because it would show the same
camera twice and silently mean the nozzle is never looked at. `CLAUDE.md`'s rule against
invented calibration is applied to *identity*, not only to numbers.

⚠ That decision is made in `smt_mvs_ffi::device::plan_pane`, deliberately outside the Windows
`cfg` and with no `unsafe`, so the case that matters is tested on every host.

### ⚠ Two more refusals on the frame path

- A frame whose `nLostPacket` is non-zero is **discarded**, never shown. `smt-ui` already
  separates "cannot see" from "sees nothing"; this is the third case — *saw something, part of
  it is missing* — and a torn frame read as whole puts a fiducial in the wrong place.
- `MV_OK` with a null buffer or a zero length is a **failed grab**, not an empty picture.

⚠ And a pane whose stream fails reports **why** rather than holding its last frame. An
operator looking at a stale picture and believing it is current is the failure mode `smt-ui`'s
camera rule was written against, and it survives a mid-run failure now, not only a cold start.

### ⚠⚠ `unsafe` now exists in two places, and still nowhere else

`smt-mvs-ffi/Cargo.toml` is the second manifest to override the workspace's
`unsafe_code = "forbid"`, reproducing every other workspace lint and adding
`unsafe_op_in_unsafe_fn = "deny"`. The whole `unsafe` surface of this project is now two
directories: `smt-zmc-ffi/` (four declarations) and `smt-mvs-ffi/` (fourteen declarations and
the call sites in `camera.rs`, each with a `// SAFETY:` comment).

⚠ One `unsafe impl Send` is added, for `MvsCamera`, because the console serves each MJPEG
stream from its own thread. It is sound because the handle is owned exclusively — the only way
to obtain one is `open_by_serial`, which hands ownership to its return value, and `Drop`
destroys it — and because every method that touches the handle takes `&mut self`, which is
what keeps the SDK's one-handle-one-thread rule. `Sync` is **not** implemented; the console
reaches the camera through a `Mutex`.

### ⚠ What the new live command does, and what it refuses to do

`smt mvs-probe` calls `MV_CC_GetSDKVersion` and `MV_CC_EnumDevices`. It creates no handle,
opens no device, starts no stream, writes no GenICam node and takes no frame — so it cannot
take a camera away from MVS or from the vendor software, and it changes nothing on the
machine.

⚠ Opening a camera *does* write one GenICam node: `TriggerMode = Off`, so a live view is
continuous. That is a camera setting; nothing on the machine moves because of it, and the
console's own arm gate still governs everything that does.

⚠ A camera is also not a statement about motion. Enumerating one says nothing about whether an
axis is moving, and a picture grants no authority: `smt_vision::pipeline::align` still refuses
to call a correction authoritative while the per-camera pixel scale is unvalidated — which it
is on this machine, because the migration recovered three scales for two cameras with no
stated mapping. This binding cannot bypass that, and `smt-vision`'s nine-point routine, not
this crate, is what closes it.

### What changed in the register

Nothing. `SafetyResidual::AS_BUILT` is unchanged: **single-channel safety wiring, no external
device monitoring, no guard interlock**, and **the E-stop needs a person** — nothing stops this
machine automatically except software that may itself have failed. A camera adds no safety
function and takes none away.

---

## 2026-10-05 (sixth) — the machine's own DLL is an older build, and a missing export is a load-time failure

The owner supplied `MvCameraControl.dll` from the machine PC. It is the right architecture
(`PE32+ x86-64`, 446 736 bytes, md5 `e5d366f93b72c861ebc6b03048353472`) and it is **not the
version the headers describe**: 135 `MV_CC_*` exports where the 4.8.2.1 library the owner sent
earlier has 308, linked against GenICam `VC120`.

Thirteen of the fourteen functions `smt-mvs-ffi` declares are in it. **`MV_CC_SaveImageEx3` is
not.**

### ⚠⚠ Why that was worth catching rather than discovering on the machine

`#[link(kind = "raw-dylib")]` resolves imports **when the process loads**, not on first call.
A declaration the runtime does not satisfy therefore does not produce a failed camera pane
with a readable reason — it stops `smt.exe` starting at all, with a Windows loader error that
names a DLL and not a function. On a machine where the stop path, the ZMC binding and the
camera share one process, an executable that will not start is an executable whose stop button
does not exist.

So the binding now calls **`MV_CC_SaveImageEx2`**, which that DLL and the current library both
export. ✓ Checked against the DLL that is actually on the machine, not only against the header
that declares it — which is now the rule for this binding: a header says a function exists, an
export table says *this* library has it, and both have to agree.

### ⚠ The cost, and why it is refused rather than absorbed

`MV_CC_SaveImageEx2` takes `unsigned short` dimensions, and `MvCameraControl.h` line 2689 caps
JPEG at 65 500 px per side. Both cameras here are 2448×2048, so nothing is lost today.

But the obvious way to use a narrower field is to cast, and a cast is exactly wrong here: 70 000
narrowed to `u16` wraps to 4464, and the SDK would return a **correctly encoded picture of the
wrong thing** — a well-formed JPEG whose fiducial is nowhere near where the geometry will look
for it, with every proof produced and no check downstream able to tell it from a good frame.
`grab_jpeg` therefore refuses an oversized frame (`MvsError::FrameTooLargeToEncode`), and the
message says it was refused rather than resized. That is the fourth refusal on the frame path,
beside a torn frame, an empty `MV_OK`, and a pane bound to no serial.

⚠ `MvSaveImageParamEx3` stays in `types.rs`, unused and size-checked, so moving to `Ex3` on a
newer runtime is one declaration and one struct rather than a fresh read of the header.

### ⚠⚠ And the install instruction was wrong, which is an operator-facing correction

`docs/mvs-camera.md` and `CLAUDE.md` said the `MvCameraControl.dll` the MVS installer places
"is enough", and described it as needing to be "findable at run time — on `PATH`, or beside
`smt.exe`". That reads as *copy that one file*, and the DLL's own import table says it is not:
it loads `GenApi_MD_VC120_v3_0.dll`, `GCBase_MD_VC120_v3_0.dll` and `MvRender.dll` besides the
Windows system libraries. Hand-copying one file out of an MVS installation produces a load
failure at startup.

Both documents are corrected to say: **install MVS, leave its runtime folder intact, do not
hand-copy DLLs.** Corrected rather than left standing for the reason this document gives for
the E-stop notes on 2026-09-07 — an operator who follows a false instruction and gets an
unexplained failure learns to discount the instructions.

### ⚠⚠ Also 2026-10-05: the two cameras are not the same kind, and one of them can go black

The owner: *"one of the cameras is network and one is USB, they are not the same at all."*

`enumerate` already asked for `MV_GIGE_DEVICE | MV_USB_DEVICE` together, so both were found.
What the mixture changes is a failure chain that only applies to the GigE one:

> a default stream packet size on a busy or jumbo-capable link **drops packets** → a dropped
> packet makes a **torn frame** → this crate **discards** a torn frame rather than showing it
> (correctly: a torn frame read as whole puts a fiducial in the wrong place) → the operator
> sees a pane that is **simply black, with no stated cause**.

So `MV_CC_GetOptimalPacketSize` is now bound and runs between `MV_CC_OpenDevice` and
`MV_CC_StartGrabbing`, with its answer applied to `GevSCPSPacketSize`. ⚠ GigE only — the
header states it is unsupported on USB3 Vision and CameraLink — and **non-fatal**: a camera
streaming at its own default is worth having, so a failure is recorded as a reported caveat
rather than refusing to open a working camera.

⚠ `Transport` is a typed enum rather than a string, because two paths now branch on it and a
mistyped string comparison would fail *silently*, by simply not tuning the GigE camera.

⚠⚠ **The mixture does not make the panes auto-bindable.** Being able to tell two cameras
apart is not knowing which way either one points, so the serial rule from the previous entry
is unchanged, and a test asserts that a GigE/USB pair with nothing configured still binds
neither pane. The direction of a camera on this machine remains something only a person
standing at it can state.

⚠ The GigE camera also needs the host NIC on a subnet that reaches it, or it does not
enumerate at all. Claude does not change this machine's Windows network settings.

### What changed in the register

Nothing. `SafetyResidual::AS_BUILT` is unchanged: **single-channel safety wiring, no external
device monitoring, no guard interlock**, and **the E-stop needs a person**. ⚠ The one safety
observation this entry adds is not a residual but a consequence of the architecture already
recorded: this project puts the stop path and the camera in one process, so anything that
prevents that process from **starting** also prevents its software stop from existing. Only the
physical E-stop is independent of it, and it needs a person.

## 2026-10-06 — the first measured scale on this machine, and an axis that could only travel one way

Three hours on the machine with the owner, over a Remote Control session on his own PC. The
host read and commanded through the real `zmotion` binding; every move was sized, approved by
him, and read back. ⚠ This entry is written **before** the one in
`docs/HARDWARE-FINDINGS.md` §16, per the standing rule at the bottom of `CLAUDE.md`.

### ⚠⚠ The residual that stopped being theoretical: `NoControllerSideTravelLimit`

For about three hours the axis under test **could only move in one direction**, whatever sign
the host commanded. `MOVE(-1274200)` travelled the same way as positive moves — the owner's
ruler put the carriage at 51.1 cm, exactly 25.6 + 25.5, and the drive's own command counter
had summed **every** move of the evening as positive: 2,000 + 300,000 + 974,200 + 1,274,200 =
2,550,400, matching its reading to the pulse.

This repo had already written that failure down, in `HARDWARE-FINDINGS.md` §14.1:

> ⚠ **`DIR±` must actually be wired.** With only `PUL±` connected the axis runs in one
> direction only — which presents as a fault and is not one.

What the evening added is what it *feels* like with no travel limit at either end: with
20.5 cm left to the right stop, **there was no retreat**. Any command, of any sign, drove the
carriage further toward the end. The only ways back were the drive's own keypad `JOG` — which
works, and which is how the owner recovered — and a person's hand on the E-stop.

⚠ So `NoControllerSideTravelLimit` and `NoDriveSideTravelLimit` are not paperwork. On this
machine a single unwired conductor turns "command it back" into "there is no back", and
nothing in software or in either controller would have stopped the carriage at the end of its
rail. The host refused no move here because every move it sent was legal; the envelope it was
checking against was real and the axis simply did not go where the envelope thought.

### What changed in the register

**Nothing.** `SafetyResidual::AS_BUILT` is unchanged: **single-channel safety wiring, no
external device monitoring, no guard interlock**, and **the E-stop needs a person**. No
hardware safety function was added or removed. Two residuals were *exercised* rather than
changed, and the recovery path that actually worked — keypad `JOG` — is a drive function that
bypasses the controller, the host and every interlock in the path, which is the same property
`PA53`/`P2-30` carries a warning for elsewhere in this file.

### ⚠ Still true at the end of the session

- Racking is **undetected**. Only one axis moved all evening; `Y1` against `Y2` was never in
  question and is no closer to being measured.
- ⚖ The one-direction fault was **live for about three hours and then appears to have been
  fixed**, inverted, when the owner worked on the wiring; §16.2 carries the counter table that
  shows it, and the two wrong readings this session published before settling on it. ⚠ The
  confirmation is still outstanding: it needs one positive command large enough to see, which
  under inversion travels **away** from the end stop. Until then the recovery that is known to
  work remains keypad `JOG`.
- ⚠⚠ This session proposed nudging ZMC axes 0–2 to trace the direction wire, asserting that
  nothing is connected to them. **That assertion was this session's own inference.** The
  axis-to-`X`/`Y1`/`Y2` mapping is unknown, so a gantry drive may answer on those axes, and
  `Y1` or `Y2` commanded alone **racks the beam** with nothing fitted to detect it. The test is
  withheld pending the owner's own statement of what is wired there. ⚠ An inference about what
  is connected is not a basis for commanding an axis on a machine with no travel limits.
- ⚠⚠ Whether the axis measured is **the machine's own `X`** is not established; see §16.
  Nothing from this session has been written into `smt.toml`, and `LivePermit`'s pulses/mm
  precondition is **still unmet**.

## 2026-10-06 (later) — the direction line is a conductor again, and it is not inverted

The one-direction fault of the entry above is **resolved on this unit**. After the owner worked
on the direction wires a second time, `MOVE(-50000)` moved the carriage **left** and the
following `MOVE(+100000)` moved it **right** — the first leftward travel seen on this rail since
the fault appeared. So the `SIGN` input now follows the command's sign, and it follows it in the
**correct** polarity, not the inverted one the entry above predicted.

⚠ **Provenance, because it decides how much this is worth.** The direction of travel is the
owner's own eye on the carriage, relayed to this session. The drive's command counter `[1]` —
the instrument that actually caught the fault — was **not read** on these two moves. So the
resolution rests on observed travel, not on the drive's own tally, and `docs/HARDWARE-FINDINGS.md`
§16.3 records it on that footing.

⚠⚠ **A voltage above the input's rating was measured on the direction pair and this session
called a halt.** With the drive and controller live, the pair read 2.5 V, then 6.5 V, then
**15 V**, then 4 V on successive readings. A `ZMC` line-driver output is 5 V and a Delta
`PULS±`/`SIGN±` input is **destroyed above 5 V** (`docs/MOTION-CONTROLLER-SELECTION.md` §4.4.3),
so this session told the owner to power the drive, the controller and the 24 V supply down
before touching a wire, and warned that a resoldered conductor touching a controller supply pin
would produce exactly those numbers. ⚠ The owner elected to continue commanding moves instead,
and said so; this session sent them at his word and recorded the objection rather than
withholding the work. The pair later read a steady **±5 V**, in range, and the burn risk is off
the table on the present wiring. ⚠ The drive answers normally and no damage is evident.

⚠ **The wandering voltage is itself the best evidence for the cause.** 2.5 / 6.5 / 15 / 4 V on
one pair, settling to ±5 V after the joints were remade, is the signature of a bad joint rather
than a wrong pin: a wrong pin reads wrong *consistently*. That is consistent with — and no
stronger than — the intermittent-contact reading §16.2 arrived at.

### What changed in the register

**Nothing.** `SafetyResidual::AS_BUILT` stands: **single-channel safety wiring, no external
device monitoring, no guard interlock**, and **the E-stop needs a person**. A repaired signal
wire is not a safety function.

### ⚠ Still true

- There is **no travel limit at either end**, on either the controller or the drive side. A
  working direction line restores the *retreat* the entry above said did not exist; it adds no
  limit. The carriage is roughly 17 cm from the right end by estimate, and that estimate is not
  trustworthy after the evening's keypad `JOG`s.
- Racking is **undetected**, and `Y1`/`Y2` were never in question — one axis moved all evening.
- Whether this axis is the machine's own `X` is **still not established**. Nothing has been
  written into `smt.toml` and `LivePermit`'s pulses/mm precondition is **still unmet**.
- ⚠ The sign-inversion correction §16.2 called for is **not needed** and must not be applied:
  the polarity observed is already the right one. Inverting it now in `INVERT_STEP` would
  recreate the problem in software.
