# Schematic capture worksheet — STM32F407ZET6

Fill this in **at the machine, with the schematic in hand**. Everything in the firmware
that is still a stub is blocked on exactly these numbers, and nothing here can be
guessed: on this part the pin→peripheral mapping is fixed in silicon (AF0–AF15), so a
signal routed to a pin with no suitable alternate function cannot be driven by that
peripheral at all, however the software is written.

Until this is filled in, the on-target layer stays a skeleton **on purpose** — writing
timer and DMA code against an imagined pinout is work that gets thrown away.

---

## 1. Step / direction outputs

The step generator (`smt_firmware::stepgen`) is written and host-tested; it emits
*logical* per-axis step/dir. What is missing is only the mapping onto real pins.

| Axis | STEP pin | Port | DIR pin | Port | ENABLE pin | Notes |
|------|----------|------|---------|------|-----------|-------|
| X    |          |      |         |      |           |       |
| Y    |          |      |         |      |           |       |
| Z    |          |      |         |      |           |       |
| R    |          |      |         |      |           |       |

**Key question while capturing:** are all four STEP pins on the **same GPIO port**? If
they are, one `BSRR` write per tick drives every axis atomically, which is the cheapest
and most jitter-free option. If they are spread across ports, the ISR needs one write
per port — still fine, but worth knowing.

## 2. Master-ticker timer

The chosen architecture is a single fixed-rate ISR running the coordinated Bresenham
loop, **not** one PWM timer per axis (independent timers drift out of phase and leave the
commanded straight line; and only TIM1/TIM8 carry a repetition counter on this part —
far too few for four axes).

- Candidate timer (a basic timer is enough, e.g. TIM6 / TIM7): ______
- Is it free, or already used by something else on this board? ______

**F_tick must satisfy:** `F_tick > max_velocity × steps_per_mm` for the fastest axis,
because the generator emits at most **one step per axis per tick**.

| Axis | max velocity (mm/s or deg/s) | steps per mm (or per deg) | required step rate (Hz) |
|------|------------------------------|---------------------------|-------------------------|
| X    |                              |                           |                         |
| Y    |                              |                           |                         |
| Z    |                              |                           |                         |
| R    |                              |                           |                         |

- Chosen `F_tick`: ______ (must exceed the largest required step rate above)
- CPU budget check: at 168 MHz, a 100 kHz tick leaves ~1680 cycles per tick; the
  four-axis Bresenham loop is far below that, so there is comfortable headroom.

## 3. Encoder inputs

Use the timers' **hardware encoder mode**. Never take an interrupt per edge.

Timer budget on this part: **only TIM2 and TIM5 are 32-bit.** At most two axes get an
overflow-free position counter; a 16-bit counter (TIM3/TIM4) needs its update interrupt
to extend the count in software — cheap (once per 65536 counts, not per edge) but it
must not be forgotten.

| Axis | Has encoder? | A pin | B pin | Timer | 32-bit? | Overflow handling needed |
|------|--------------|-------|-------|-------|---------|--------------------------|
| X    |              |       |       |       |         |                          |
| Y    |              |       |       |       |         |                          |
| Z    |              |       |       |       |         |                          |
| R    |              |       |       |       |         |                          |

⚠ **If an axis has no encoder, say so explicitly.** `axis_feedback` must return `None`
for it — never a fabricated zero. `None` correctly disables following-error detection for
that axis; a fake position would silently defeat it.

## 4. Host UART and DMA

| Signal | Pin | Port | AF | Peripheral |
|--------|-----|------|----|-----------| 
| TX     |     |      |    |            |
| RX     |     |      |    |            |

- Baud in use today: 115200. Does the wiring support 460800 / 921600? ______
  (Test it — do not assume; per `CLAUDE.md` this is a free win only if the cabling holds.)
- **DMA stream/channel used by this USART:** ______
- **Conflicts?** On the F407 the DMA request mapping is fixed. Record which streams the
  UART needs so nothing else is later assigned the same one.

## 5. Limits, valves, vacuum

| Signal | Pin | Port | Active level | Notes |
|--------|-----|------|--------------|-------|
| Limit X |    |      |              |       |
| Limit Y |    |      |              |       |
| Limit Z |    |      |              |       |
| Limit R |    |      |              |       |
| Vacuum valve |  |  |              | sub-ID 0x01 |
| Purge valve  |  |  |              | sub-ID 0x02 |
| Vacuum switch |  |  | active-LOW at pin | **SMC ZSE30A-01-N-L**, NPN open-collector. Pull up to **3.3 V only** — its 24 V rail would destroy the pin. Setpoint/hysteresis are set on the sensor, not in software; legacy 156/150 no longer apply. |
| ⚠ Drive ENABLE / kill line | | | | see below |

## 5b. Conveyor — the inline board transport

The machine is an inline three-rail placer and `smt_supervisor::board_cycle` now runs the
board cycle automatically: take a board from upstream, hold it, place, hand it downstream,
repeat. **None of the signals below are mapped in our firmware yet**, which is why that
cycle currently works on a stopwatch rather than on evidence.

| Signal | Pin | Port | Active level | Notes |
|--------|-----|------|--------------|-------|
| Infeed rail motor (前段进板) | | | | on/off, one direction is enough for production |
| Placement rail motor (贴片段传板) | | | | |
| Outfeed rail motor (后段送板) | | | | |
| **Board sensor — placement section** | | | | ⚠ **The highest-value input on this page.** With it, "the board has arrived" is a measurement; without it, it is `LineTiming::infeed_travel` elapsing. See below. |
| Board sensor — infeed | | | | needed before the machine can hold a second board ready while placing the first |
| Board sensor — outfeed | | | | lets "the board has cleared" be measured instead of timed |
| **Board stop / clamp** | | | | ⚠ nothing confirms the board is arrested and held; `BoardPosition::InPlace` is the host asserting it (`TransportGap::ClampNotMapped`) |
| SMEMA board-in (联机传板输入) | | | | input: upstream has a board |
| SMEMA ready-out | | | | output: we can receive |
| SMEMA board-out (联机送板输出) | | | | output: we have one to give |
| SMEMA downstream-ready | | | | input: they can take it |
| Signal tower red / yellow / green | | | | three outputs |

Three questions to answer at the machine:

- **How long does a board take from the upstream hand-over to under the gantry?** Time it
  with a stopwatch; that number is `LineTiming::infeed_travel` and, until the
  placement-section sensor is mapped, it *is* how arrival is decided. Too short and the
  gantry starts placing onto a board still moving.
- **How long to clear the outfeed?** Same, for `LineTiming::outfeed_travel`.
- **What polarity is each SMEMA line?** The contract deliberately asserts nothing about
  this; record it here.

⚠ **Throughput note, deliberately not built yet.** A real inline placer accepts the *next*
board into the infeed section while it is still placing the current one — that overlap is
where line throughput comes from. `smt_contract::conveyor` tracks one board position for
the whole machine, so it cannot do that: one board in, placed, out, then the next. Adding
it needs per-section board tracking **and** the infeed sensor mapped, because holding a
second board on a rail you cannot see is how two boards end up touching. Map the infeed
sensor and this becomes worth building; guess at it and it is not.

## 6. ⚠ Safety — the parts that matter most

A hardware E-stop **is** fitted (2026-09-07): it cuts drive power in the power path and
the controller stays locked out until it is released. It is **single channel**, and it
needs a person. `disable_drives()` is the firmware's entire *automatic* stop story, and
it is software running on the same chip that might be the thing that failed.

- Which line removes motion power, and does driving it work **without** firmware
  cooperation? ______
- `disable_drives()` must **also halt the step timer**, not merely stop feeding
  setpoints — otherwise a running step ISR keeps pulsing after the "stop". Currently
  marked as a TODO in `safety.rs` / `board.rs`.
- ⚠ **Which MCU input carries the E-stop state?** The legacy controller reads it (the
  machine will not run while the button is latched) but the pin is not identified. Record
  it here; until then `firmware-stm32f407` configures no E-stop input and
  `smt-firmware` must not claim to read one. Note the direction: firmware **observes**
  this input, it must never be in the stop path.

## 7. Open hardware questions to settle at the machine

> **Partly answered by the 2026-09-06 machine inspection — see
> [`HARDWARE-FINDINGS.md`](HARDWARE-FINDINGS.md).** The board carries `Z1..Z12`
> connectors and `贴头限位检测 1..12`, so **each head has its own Z stepper and its own
> home sensor**; the gantry is driven by three 400 W servos (reported), and the nozzle
> stepper drivers are **external** to this board. `AXES = 4` is therefore known-wrong,
> and the questions below are updated accordingly.

1. **Is the R axis closed-loop or open-loop — and where is it driven from at all?**
   No rotation drive was identified in the inspection; the `Z1..Z12` connectors are Z
   only. If R is open-loop, no following-error detection is possible and
   `axis_feedback(R)` must stay `None`. (`CLAUDE.md`, still open.)
2. **Is Y2 slaved to Y1 inside the servo drive, or must the controller emit two
   synchronised pulse trains?** This decides whether firmware has one Y axis or two.
   ⚠ If two, commanding them to different targets **racks the gantry** and damages the
   mechanism — a hard invariant is required, and no automatic stop catches racking (the
   E-stop cuts the motors; it cannot tell that the gantry racked).
3. **What do the `Z1..Z12` lines actually carry — one STEP per head with a shared DIR, or
   enable/select lines over a shared step bus?** Twelve heads needing STEP+DIR would be 24
   signals. Each option implies a different head control loop; do not model the per-head Z
   axis until this is settled.
3. **Which nozzle is fitted on which head?** There is no sensor for this — a standing
   residual from the migration work (a silent 0.28 mm / 0.5 mm error if wrong).
4. Payload byte layout of the legacy protocol (float32 vs fixed-point vs step count) —
   confirm by logging live serial traffic **before** the machine is repurposed.

---

## What is already done and does *not* depend on any of the above

- `smt_firmware::stepgen` — the coordinated Bresenham master-ticker loop, host-tested
  (straight-line deviation bounded to one step, at most one step per axis per tick,
  reversal handling, exact arrival).
- `Hardware::command_axis_targets` — the coordinated, atomic HAL interface.
- `smt-job` / `smt-planner` — board program parsing and jerk-limited motion planning,
  producing checkpoints in mm/deg/seconds.

The remaining on-target work is genuinely small once this worksheet is filled: a timer
init, an ISR that calls `StepGen::tick`, and a `BSRR` write.
