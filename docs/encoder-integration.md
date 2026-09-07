# Linear-encoder integration — SIKO MSK500AS (closing the loop)

Two SIKO **MSK500AS** magnetic linear encoders were purchased (owner, 2026-09) to give
real position feedback on two axes. Today the controller has **no encoder feedback**
(`firmware-findings.md §5`): the firmware counts its own step pulses, so every axis is
open-loop and following-error is not computable. These encoders close the loop on the
two axes they are fitted to — **once the rewritten firmware reads them**. The current
vendor firmware does not, so wiring alone changes nothing until Phase 4.

This note records the confirmed hardware so the firmware and `smt_link::motion` can be
wired without re-deriving it. Datasheet: `MSK500AS-en.pdf` (SIKO Art. 87336).

## The two units

| unit | wires | resolution | index (ref) | output | likely axis |
|---|---|---|---|---|---|
| A | **8** | **5 µm** (0.005 mm) | **yes** (periodic index) | RS422 differential, inverted | a fine axis (X or Y) |
| B | **6** | **25 µm** (0.025 mm) | no | RS422 differential, inverted | the other axis |

Both are **RS422 differential** (they carry `/A` `/B`). System accuracy ±25 µm, repeat
accuracy ±10 µm, pole length 5 mm.

## Electrical — three rules that protect the MCU

1. **Power the encoder at +5 V, not 24 V.** Supply is 5–30 V, but the push-pull output
   HIGH is ≈ `UB − 2.5 V`; at 24 V that is ≈ **21.5 V**, which destroys a 3.3 V STM32
   pin. At 5 V the signal stays ≈ 5 V and is manageable. (`brown` = +UB → +5 V,
   `black` = GND.)
2. **Never wire the signals straight to the STM32.** RS422 is differential; put an
   **RS422 line receiver** (e.g. AM26LS32 / MAX3095) between the encoder and the MCU. It
   turns each differential pair into a single-ended 3.3 V logic line.
3. **Terminate RS422 with 120 Ω** across each differential pair at the receiver
   (`A`//`/A`, `B`//`/B`, and `I`//`/I` on unit A) — the MSK500 manual requires it, and
   the cables are long.

## Wire colours (from the datasheet)

| colour | signal |
|---|---|
| red | A |
| yellow | /A |
| orange | B |
| green | /B |
| blue | I / R (index / reference) — unit A only |
| violet | /I, /R — unit A only |
| brown | +UB → **+5 V** |
| black | GND |

## STM32F407 pin plan

Only **TIM1** and **TIM8** are free advanced timers with encoder mode — the current
firmware uses TIM2/3/5/7/9/10 for step pulses and TIM4 as a timebase
(`firmware-findings.md §3`). That is exactly two encoder inputs, so **these two units are
all the closed-loop axes the existing timer budget allows**; the remaining axes stay
open-loop unless timers are freed.

| unit | receiver out A → | receiver out B → | index → |
|---|---|---|---|
| A (5 µm, with index) | **PA8** (TIM1_CH1) | **PA9** (TIM1_CH2) | a free GPIO (precise home reference) |
| B (25 µm, no index) | **PC6** (TIM8_CH1) | **PC7** (TIM8_CH2) | — (home this axis on its mechanical limit switch) |

The firmware configures each timer in **quadrature encoder mode** (counts A/B edges).
The datasheet resolution (5 µm / 25 µm) is the measuring step; **confirm counts-per-mm
empirically** by jogging a known distance and reading the counter delta — do not assume
a factor. Provisionally that is ≈ 200 counts/mm (unit A) and ≈ 40 counts/mm (unit B).

> ⚠ **Verify the pins are actually free on this board.** PA8/PA9 and PC6/PC7 are not in
> the firmware's known step/input map, but they could be wired as GPIO. Confirm with a
> continuity check or the schematic before soldering — this is the one thing a photo
> cannot settle.

## Homing

- **Unit A** has an index/reference mark → use it for a precise home on that axis.
- **Unit B** has no index → home that axis on its existing mechanical limit switch; the
  encoder then gives incremental position from that datum.

## Software side — already prepared

`smt_link::motion::MotionTracker` is ready for these:

- mark the equipped axis `set_feedback(axis, AxisFeedback::Closed)`,
- feed the firmware-reported measured position with `note_measured(axis, mm)`,

and it produces a real `following_error = measured − commanded` (else `None`). Nothing
else in the host changes. Until the firmware reports the position, the axis honestly
stays `OpenLoop`.

## Dependencies / order of work

1. Confirm the free pins (continuity/schematic).
2. Build the RS422-receiver interface (+120 Ω, 5 V supply).
3. Rewrite firmware reads TIM1/TIM8 in encoder mode + index for home (**Phase 4**,
   behind the flash-restore gate — `commissioning-gates.md` Gate 3).
4. Host marks the axes `Closed` and consumes the reported position.

Steps 1–2 can proceed now; the closed-loop benefit lands only after step 3.
