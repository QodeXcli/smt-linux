# Flash readiness — `firmware-stm32f407`

Audit date: 2026-09-07. Audited because the machine owner intends to flash the STM32F407
tomorrow.

## Verdict

**Do not flash tomorrow.** Not because the code is bad — six real defects were found and
fixed today, and it now builds clean for the target — but because flashing gains you
nothing yet and costs you the only working controller you have.

Concretely, if you flashed the current firmware onto the board:

1. It would boot and drive the drive-enable line to DISABLED.
2. It would receive nothing from the host, because it speaks USART2 and the machine's PC
   link is **UDP over Ethernet** (`FIRMWARE-FINDINGS.md`).
3. After 100 ms of host silence the watchdog would trip and latch a local stop.
4. It would sit there. **The machine cannot move under this firmware** — there is no step
   ISR; `command_axis_targets` records a target and emits no pulses.

That is the correct, safe failure. It is also a machine that does nothing, in exchange for
erasing the vendor firmware that currently runs your line.

## The gate that actually blocks this

`commissioning-gates.md` gate 3: **a proven flash restore.** Not "we have a .hex" — a
demonstrated round trip:

1. Read the existing flash out over SWD (`probe-rs read`/`st-flash read`), twice, and
   confirm the two dumps are byte-identical.
2. Check whether RDP (read-out protection) is set. If it is, the read returns zeros or
   fails, and **erasing is irreversible** — stop there.
3. Write the dump back to a *different* board, or accept that the first restore attempt is
   also the first test of the restore.

Until step 1 and 2 come back clean, flashing is a one-way door.

## Defects found and fixed (2026-09-07)

All six were live in the code as committed. Each is fixed; each is worth reading, because
the same class of mistake will recur when the schematic constants get filled in.

### 1. `now_ticks` returned a wrapping 32-bit counter as a `u64` — the watchdog disarmed

**Severity: highest.** `Board::now_ticks` returned `u64::from(DWT::cycle_count())`. The
DWT cycle counter is 32-bit and wraps every 2^32 core cycles — **268 s at the 16 MHz HSI,
25.6 s at 168 MHz.** Zero-extending it makes `now` jump backwards at every wrap.

Every consumer in `smt-firmware` computes elapsed time with `saturating_sub`, so a
backwards jump produces no error, just silently wrong answers in the two worst places:

- `Watchdog::silent_for` returns **0** for a whole wrap period after each wrap. The
  host-silence watchdog — the firmware's *only* automatic stop when the link dies — stops
  tripping. Every ~25 s at full clock, the machine spends the next 25 s with no watchdog.
- `Trajectory::setpoint` takes its `now <= first.at_tick` branch and returns the **first**
  checkpoint's position, commanding the gantry back to an old location. An unexpected
  move, from a clock rollover.

**Fixed:** the counter is extended to a true 64 bits with a high half bumped on each
observed wrap, inside `interrupt::free` so a future ISR cannot lose a wrap. Requires being
polled more often than once per wrap period, which the free-running loop is by orders of
magnitude.

**Pinned:** `Hardware::now_ticks` now specifies full-`u64` monotonicity as a contract, and
`watchdog.rs` carries a test showing exactly how a backwards clock disarms the watchdog —
so the next HAL implementation cannot repeat this by accident.

### 2. GPIO helpers silently ignored ports F–I

`configure_input`/`configure_output` matched only `'A'..='E'` and fell through to
`_ => {}`. The legacy firmware's limit and home inputs are on **PF0-3/5-7, PB8, PC13/14,
PE4, PG10** — mostly ports the helpers ignored. Filling in the real pins would have
produced unconfigured inputs and a helper that reported success.

**Fixed:** all four helpers now cover A–I via a single macro, and `port_is_supported`
exists so a configured port can be checked at compile time.

### 3. GPIO clocks were enabled for A–E only

`Board::init` enabled `gpioaen..gpioeen`. A GPIO write to an unclocked port **silently
does nothing**. Two consequences, the second one serious:

- Limit inputs on PF/PG would read `0` regardless of the switches.
- If `drive_enable::PORT` were ever set to F–I, `disable_drives_hard()` — the firmware's
  entire stop path, including in the panic handler — would be a **no-op**.

**Fixed:** all nine port clocks are enabled before any pin is touched, and
`board_config.rs` carries `const` assertions that every configured port is one the helpers
drive, so an unsupported letter is a build error rather than a bench surprise.

### 4. Limit-switch polarity was inverted

`read_limit` treated HIGH as triggered. The legacy firmware reads these inputs
**active-LOW at the pin** (`FIRMWARE-FINDINGS.md`, Finding 5). With the wrong sense the
firmware reads *clear* at exactly the moment an axis reaches its end stop, and keeps
driving into it.

**Fixed:** polarity is now `axis_pins::LIMIT_ACTIVE_LOW`, defaulting to the legacy
behaviour. ⚠ Still confirm at the MCU pin — an optocoupler in the path inverts again.

### 5. Inputs had no pull configured

`configure_input` set MODER and never touched PUPDR. The vacuum switch is an **SMC
ZSE30A-01-N-L, NPN open-collector**: it only ever sinks, so with no pull-up it floats and
reads noise. The code comments said a pull-up was required; nothing configured one.

**Fixed:** `configure_input` takes a `Pull`, and `init` pulls each input to its *inactive*
level, derived from the same polarity constant the read path uses so the two cannot drift
apart. ⚠ Prefer an external 4.7–10 kΩ to **3.3 V** next to the servo drives; never pull up
to the sensor's 24 V rail.

### 6. USART2 was configured with its pins left as plain inputs

`configure_host_uart` set BRR and CR1, with a comment saying the PA2/PA3 AF7 setup "must
be set up here first" — and no code doing it. The UART would have been enabled onto pins
that were not connected to it.

**Fixed:** `configure_alternate` is implemented and called for both pins, and BRR is
computed from the baud constant rather than hard-coded. The larger point stands and is now
documented in the function: **this is probably the wrong peripheral entirely**, because
the link is UDP.

## What still has to happen before this firmware can do anything

Ordered by what blocks what.

| # | Item | Blocks | Who |
|---|---|---|---|
| 1 | Read out + verify restore of vendor flash | flashing at all | you, at the machine |
| 2 | Packet capture of the legacy UDP link | the host link, the axis map | you (`CAPTURE-GUIDE.md`) |
| 3 | Fill `board_config.rs` from the schematic | any correct I/O | you (`SCHEMATIC-WORKSHEET.md`) |
| 4 | Replace USART2 with the Ethernet/UDP path | host communication | me, after 2 |
| 5 | Step-generation ISR + pin writes | any motion | me, after 3 |
| 6 | Encoder feedback (or `None` per open-loop axis) | following-error detection | me, after 3 |
| 7 | PLL to 168 MHz, re-derive `WATCHDOG_DEADLINE_TICKS` | useful step rates | me, after 5 |

Items 5 and 6 are the two deliberate stubs in `board.rs`; the *algorithms* are done and
host-tested in `smt_firmware::stepgen`, what is missing is which timers and pins.

## When you do flash, the first bring-up

⚠ Not a full commissioning procedure — see `commissioning-gates.md` and
`MEASUREMENT-PROTOCOL.md`. The minimum:

1. **Drives mechanically disconnected.** Not just disabled — unplugged.
2. Verify `drive_enable` with a meter: does the pin sit at the DISABLED level from the
   moment the board powers up, before and after `Board::init`?
3. Verify the valve pins sit de-energised at reset. ⚠ `VALVE_ACTIVE_HIGH_ENERGISES` set
   backwards energises both valves the instant the pins are configured.
4. Only then reconnect one axis, with the E-stop in reach.

## Safety note

The machine's E-stop is fitted and works: it cuts motor power in the power path, and the
controller stays locked out until it is released (`SAFETY-RESIDUALS.md`). It is the only
stop that survives this MCU hanging — and it needs a person to press it. Nothing in this
firmware stops the machine automatically except software running on the chip that might be
the thing that failed.

⚠ Which MCU input carries the E-stop state is **not identified**. The legacy controller
reads it; we have not found the pin. Until `SCHEMATIC-WORKSHEET.md` records it, this
firmware configures no E-stop input, and `smt-firmware` does not claim to read one. When
it is found: firmware **observes** that input, and must never be placed in the stop path.
