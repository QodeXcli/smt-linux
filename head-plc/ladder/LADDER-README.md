# LADDER-README: head PLC ladder v0

Status: PROPOSAL, drafted 2026-11-01. The clone PLC (listed as "F3U48-30-16H-4AD-2DA-2T-USB-Ethernet", bought 2026-11-01) is
DECIDED for the head, NOT FITTED and NOT POWERED. The head board died on 2026-10-29.

**Not compiled in GX Works2. Not run on the clone or on any PLC.** Neither GX Works2 nor a PLC exists in the authoring
environment. Everything marked "verified" below means "verified on a Python model of this exact text", nothing more.

**Outputs at STOP, power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone** (gate G3, bench T3). The valve
policy in this ladder (HOLD or DROP) is something the ladder writes while it runs. It can NOT override what the pins do when the
ladder is not running. HOLD in particular holds the last state only while the ladder scans (host silent, watchdog trip): the first-scan
rung captures `D621` from the `Y40-Y47` output image, and on a real FX3U that image is cleared at power-up and at STOP to RUN, so after a PLC reset, power cycle or STOP to RUN the valves most likely come up OFF (INFERRED from FX3U behaviour, UNVERIFIED on the clone). HOLD is not persistence across a reboot. **This is not a safety function.** The standing residuals are unchanged: single-channel E-stop that needs a
person, no external device monitoring, no guard interlock, no controller-side travel limit (the Z LIMIT check below is a
courtesy duplicate of a host check, on counts that can be wrong), an uncertified controller with opaque firmware, and a stop
accepted by this PLC says nothing about the other controllers (a stop must reach all of them, over separate links).

Tags: CONFIRMED (with source), INFERRED, GUESS, UNKNOWN, PROPOSAL, CLONE-DEPENDENT.

## 1. Files

| File | What | State |
|---|---|---|
| `head_v0.il.txt` | Module A (supervisor) as instruction list: 477 rungs holding 2351 instructions, then one `END` line (not a rung, not counted in the 477; 2352 lines once comments are stripped). About 7300 steps (INFERRED from the FX-series step formula 1 + 2 per 16-bit operand, 1 + 4 per 32-bit operand; the clone's program memory is UNKNOWN). One instruction per line, a comment per rung, the module B insertion point (before `END`), header statements. | PROPOSAL. Standard instructions only. Not compiled. Hand-maintained: see section 8. |
| `head_v0.ladder.txt` | ASCII ladder of the same logic, ending with `|--[END]|`. Axes 0 and 1 are drawn, axes 2 to 15 are listed as repeat ranges. | Redrawn from the IL by `check_il_parity.py --draw`; a test proves the shipped file is that output. |
| `DEVICES.md` | Every D, M, T, X, Y device used. The Z home inputs `X0-X7` are placeholders. | PROPOSAL. A check proves every device the IL uses is listed. |
| `axis_pins.json` | 16 axes, every PUL, DIR, polarity and busy flag, the instruction family, the start timeout and the ramp unit. ALL NULL. | UNKNOWN. Nothing in the repository knows these. |
| `gen_axis_blocks.py` | Generator for module B (the clone-dependent motion blocks). REFUSES to emit while anything is null. | Tested against a Python pulse-engine stand-in only. |
| `check_il_parity.py` | Python model of the IL subset used, scenario suite, differential run against `host/mock_plc.py`, mutation self-test, ladder redraw. | Runs here. Proves the text against the model, not the clone. |
| `test_gen_axis_blocks.py` | Unit tests for the generator and for module B spliced into module A. | Runs here. |

Module B is BLOCKED on the seller's manual: pulse instruction family, header pinout, polarity, busy flags, ramp unit and count
readback are all UNKNOWN. Until it exists, `M46` (motion body present) stays OFF and module A refuses every MOVE_ABS and MOVE_REL
with RANGE on the first named axis. That is deliberate: a body that cannot move must not pretend to.

## 2. How to enter it into GX Works2

The clone's own programming software is UNKNOWN (the seller may supply something else, or GX Works2 may not accept the board).
The mnemonics are FX3U names, so the steps below assume GX Works2 with project type FX3U. This has not been tried.

1. New project, series FXCPU, type FX3U, language Ladder. Open the instruction-list view.
2. `;` starts an annotation in `head_v0.il.txt` and is not part of the program. Strip comments and blank lines:
   `sed -e 's/;.*$//' -e '/^[[:space:]]*$/d' head_v0.il.txt > head_v0.gx.txt` (GNU sed; the result is 2352 lines, the last one `END`).
   Whether GX Works2 accepts pasted text in the list editor is UNVERIFIED; the alternative is typing the rungs.
3. The program must end with `END`, and nothing may follow it. A program without `END` does not convert in GX Works2 (FX3U
   behaviour, UNVERIFIED on the clone's software). `END` is the last line of `head_v0.il.txt`; the checker requires it there and
   counts it as no rung. In the ladder view it is the `[END]` coil at the bottom. Module B goes before it, at the marked insertion point.
   GX Works2 may append `END` by itself in ladder view; whether it does so for list-mode entry is UNVERIFIED, so type it.
   A rung is a run of contacts (`LD`, `LDI`, `AND`, `ANI`, `OR`, `ORI`, compare contacts, `ANB`, `ORB`) followed by one or more
   outputs or application instructions. Every rung starts with `LD` or `LDI` or a compare `LD`, so the next such line after an
   output starts a new rung. (`END` is the one instruction that is not part of a rung.)
4. Compare contacts: `LD=`, `AND<>`, `ORD>` and so on. A `D` after the prefix is the 32-bit form. Some GX Works2 versions write
   these differently on screen; the meaning is the same.
5. Digit groups (`K4M432`, `K2Y40`) all start at a multiple of 8 (octal for X and Y); a static check enforces it.
6. Do not enter module B until `axis_pins.json` is filled; see section 7.
7. Do not write to the PLC. Nothing is fitted. Writing a program to a board that is on the owner's bench is a later gate
   (`docs/HEAD-PLC.md`), not part of this task.

## 3. What is verified, and what is not

Verified on the Python model (a pass proves only that this text behaves as `INTERFACE.md` says under this model):

- boot: first scan, retained memory never replays a command, valves at the first scan under HOLD and DROP;
- mailbox: accept, retransmission ignored, SEQ gap rejected without touching ACK words, check word, opcodes, rejection priority;
- STOP_REQ consumed by subtraction (a late second write is not lost), STOP_ALL, epoch counting, CLEAR_FAULT with the epoch rule;
- host watchdog: no trip with a live heartbeat, trip strictly above the window (age exactly equal to the window does not trip),
  trip counted once, only CLEAR_FAULT clears it, a resumed heartbeat clears nothing;
- ARM: refused while any CAP is 0 (the v0 state), every config rule, caps at exactly the limit, latched config;
- valve gating (ON refused when not armed, stopped or watchdog-tripped; OFF-only always accepted), DROP policy;
- motion gating and the v0 RANGE refusal; a Python stand-in for module B exercising the A to B interface, DONE_SEQ, abort on
  stop and DISARM, pulse faults and the internal self-check;
- write ownership (one writer per word, statically and at run time), uniformity of the 16-fold sections, DEVICES.md and
  `head_v0.ladder.txt` consistency with the IL;
- a differential run of scripted host sequences against `host/mock_plc.py` (independent contract semantics, written by another task):
  published words equal, except `HOST_HB_AGE_MS` (10 ms timer against 1 ms) which is skipped;
- SEQ and ACK_SEQ across the 16-bit wrap 65535 to 0 (masters placed near the wrap by a test hook; a move that straddles the wrap
  keeps a correct DONE_SEQ), on the model and, as a differential script, against the mock. This depends on assumption A4 (a 16-bit
  `ADD` wraps without error), which is CLONE-DEPENDENT;
- `--selftest`: 17 deliberate slips in the IL text are each noticed (one of them is visible only at the wrap);
- the generator: refusal on the shipped null table, on every single null field of a filled example and on a list of invalid
  values, emission for both families, and module B spliced into module A run against a pulse-engine stand-in (counts, direction, completion, abort,
  start-timeout fault).

NOT verified, and not verifiable here:

- anything about the clone: scan time, timer unit, special relays, which instructions exist, program memory, retention, the
  Ethernet protocol and whether the host's writes land mid-scan or at the end of the scan;
- every instruction's operand order, flags and 32-bit forms on the clone (section 4);
- pin states at STOP, power-up, fault and Ethernet loss;
- all of module B on a real pulse engine. The stand-in is a constant-rate counter, written by the same author as the generator.
- The model, the IL and the scenario tables were written by one author. Independence comes only from the differential run
  against `host/mock_plc.py`, which does not cover every path (it does not cover two stop sources landing in the same scan).

## 4. Instruction status

A table of contents of an FX3U manual mirror was fetched on 2026-11-01. It gave instruction names and function numbers only; the
instruction pages did not load, so nothing below rests on it. Every row is UNVERIFIED: operand order, D-prefix forms, flags, ranges
and step counts are from the author's knowledge of the FX3U, and every one is CLONE-DEPENDENT (the clone is a copy, not the original).

| Instruction | Use here | Status |
|---|---|---|
| `LD LDI AND ANI OR ORI ANB ORB OUT SET RST` | contacts, coils, latches | standard FX instructions, INFERRED present on any Mitsubishi-compatible clone; UNVERIFIED on this one |
| `LD= LD<> LD> LD< LD<= LD>=`, `AND..`, `OR..` and the 32-bit `LDD..`, `ANDD..`, `ORD..` | compare contacts, 16 and 32 bit signed | UNVERIFIED. 32-bit compares are signed: a u32 SPEED or ACCEL of 2^31 or more reads negative and is refused RANGE (a deviation from the contract for values no real ceiling will reach; checked on the model) |
| `MOV`, `DMOV` | word and 32-bit moves, `K4M..` and `K2Y40` digit groups | UNVERIFIED |
| `BMOV` | two block copies (28 and 96 words) | UNVERIFIED |
| `ZRST` | first-scan clears, M and D ranges | UNVERIFIED |
| `ADD SUB DADD DSUB` | counters, SEQ arithmetic, check word | UNVERIFIED |
| `MUL T200 K10 D741` | age in ms = the current value of timer T200 x 10, 32-bit product in `D741:D742`. The source operand is a timer's current value, which is a different operand type from `D` and `K` | UNVERIFIED. Whether `MUL` accepts a timer current value as a source, and whether the 32-bit result occupies the two words the ladder assumes, are CLONE-DEPENDENT. If not, copy `T200` to a `D` word first (`MOV T200 D..`) and multiply that |
| `INC DEC` | counters, epoch | UNVERIFIED |
| `WAND WOR WXOR` | valve mask arithmetic | UNVERIFIED |
| `M8000` | always ON in RUN | FX3U name; UNVERIFIED on the clone |
| `M8002` | ON for the first scan only. The whole boot sequence keys off it | FX3U name; UNVERIFIED. If it is missing or not a one-scan pulse, none of the contract's boot guarantees hold. Bench test it first |
| `OUT T200 K6554` | timer coil with a setpoint: heartbeat age timer. 6554 x 10 ms = 65540 ms, just above the 65535 ms at which `HOST_HB_AGE_MS` saturates, so the timer never stops short of the saturation point. 10 ms is the unit of the FX3U class T200-T245 | UNVERIFIED on the clone; unit, range and whether a timer coil takes a `K` setpoint in this form are UNKNOWN. A different unit scales every watchdog time; a lower range makes the age saturate early |
| `END` | last instruction of the program, once | FX3U name; GX Works2 refuses to convert a program without it. The checker requires it as the last instruction and counts it as no rung |
| `K` and `H` constants | 16 and 32 bit, `K-1`, `HA5A5`, `HFF00` | UNVERIFIED how GX Works2 or the clone treats `K-1` in a 16-bit `MOV` |
| `DPLSY`, `DDRVI` | module B only, never in `head_v0.il.txt` | UNVERIFIED, names only, see section 7 |

## 5. Scan order and why

Per scan, in file order (INTERFACE section 4.4):

- S0 first-scan init (every rung starts with `M8002`): clear `M0-M499` and `D400-D1199`, write every host-owned word to its
  default so retained memory can never replay a command, latch STOP with cause BOOT, epoch 1. Valves: under DROP the first scan
  writes `K2Y40 = 0`; under HOLD the ladder does not write the Y points and `VALVE_CMD` takes the read-back.
  **HOLD is not a hold by itself.** It means only that this ladder stops writing the valve outputs while it scans. When the CPU is
  in STOP, has faulted, or the watchdog has reset it, no ladder runs and the pins do whatever the clone's hardware does (gate G3,
  bench T3). A valve that is ON at that moment may stay ON, drop, or follow the retained image, and nothing here can say which.
- S1 sample: the host words are copied once (`D140-D167` to `D420-D447`, `AX_CMD` to `D500-D595`); stages 2 to 4 use only the
  copies. The CAP constants are written here.
- S2 stop sources, before the mailbox: the ladder self-check (invariants of the state the previous scan left), heartbeat age,
  STOP_REQ consumed by subtraction, watchdog trip, module B fault flags. The self-check runs first on purpose: a check placed
  after the watchdog latch but before the stop latch sees a half-updated state and raises a false INTERNAL fault (found by
  the checker, 2026-11-01).
- S3 mailbox: SEQ rules, check word, rejection priority, effects, result words held in private scratch. S3b stop actions and
  aborts. S4 execute: valve outputs, Z home mirror, module B at the insertion point. S4b completions, DONE_SEQ.
- S5 publish: all published words are copied from private masters, the result group in binding order with ACK_SEQ last,
  and `PLC_HB` the very last write. A host write to a PLC-owned word is overwritten next scan and changes no logic.

Module B pulses (`M432+a` REQ, `M448+a` ABORT) are set in S3 and S3b, seen by B in S4 of the same scan, and cleared in S1 of
the next. Flags from B (`M464+a` FIN, `M480+a` PFAULT) are consumed by A in S4b and S2 and cleared there.
The watchdog age has 10 ms resolution, so a silent host is detected at the first reading above the window, up to one timer
tick plus one scan late. One epoch increment is counted per stop source per scan: two sources in the same scan add 2.

## 6. Edits an operator may make, and what they unlock

Only these lines are meant to be edited. Anything else changes the checked program.

| Tag | Line | Effect |
|---|---|---|
| `;@CAP_Z_MAX_SPEED`, `;@CAP_Z_MAX_ACCEL`, `;@CAP_R_MAX_SPEED`, `;@CAP_R_MAX_ACCEL` | `DMOV K0 D980` and the next three | Replace `K0` with a MEASURED ceiling (bench T5 to T7). While any is 0, ARM is refused CONFIG_INVALID, so nothing can be armed. BENCH ONLY. A non-zero CAP lets ARM succeed, and once armed `VALVE_SET` can switch the valves ON; the motion path stays closed while `M46` is OFF. |
| `;@ZHOME` | `LD X0` to `LD X7` | Replace the X number with the real home sensor input. Sensor type, polarity and wiring are UNKNOWN; the raw image is published and never interpreted. |
| `;@POLICY_DEFAULT` | two lines, `D144` and `D618` | Valve policy HOLD (`K0`) or DROP (`K1`) at boot, PENDING OWNER DECISION (the contract default is HOLD). Both lines must change together, and `regmap.json` and the mock must follow. |

Editing a line means `head_v0.ladder.txt` must change too (the check compares operands). `check_il_parity.py --draw` redraws it.

## 7. Module B

`python3 -I gen_axis_blocks.py` prints module B, or refuses. It refuses (exit 2, nothing on stdout, nothing written) while the family,
the start timeout, or any axis's PUL, DIR, DIR polarity or busy flag is null or invalid (and, for DRVI, the ramp unit and register),
and when two axes would share an output, a pin is one of the valve outputs `Y40-Y47`, a busy flag falls in `M0-M499` or on
`M8000`/`M8002`, or the table was written for another layout id. It never writes `axis_pins.json`; `--out` naming the pins file, the
regmap or the splice source is refused, and so is any `--out` that already exists (the file is created exclusively, so the IL, the
drawn ladder and `DEVICES.md` cannot be overwritten by a slip in the command line). To splice into a copy of the IL: `--splice-into head_v0.il.txt --out NEW.il.txt`.

- `PLSY` is a FIXED-RATE TEST BODY. ACCEL is not honoured. That deviates from INTERFACE section 7, and is for bench measurement only.
- `DRVI` is emitted only when the table says the ramp register takes pulses/s^2. No unit conversion exists, so a clone whose
  ramp is in milliseconds gets a refusal, not a guess. DDRVI drives DIR itself with the FX3U convention (ON = positive), so
  `dir_positive_on` must be true.
- Known limits, also printed in the generated header: a move that finishes in less than one scan may never show its busy flag
  and is then reported as a pulse-engine fault by the start timeout; DIR is set one scan before the first pulse and whether that
  is enough setup time for the drive is UNKNOWN; how a stop ends the pulse train is the clone's behaviour (UNKNOWN).
- Real busy flags are likely `M8xxx` specials. `check_il_parity.py` allows only `M8000` and `M8002`, so its special-device rule must
  be relaxed deliberately (and the new specials modelled) before the spliced text is checked again.

## 8. Provenance

`head_v0.il.txt` was typed by a throwaway script that expands the 16-fold per-axis sections; the script is not in the repository
and nothing regenerates the IL. The IL text is the artifact. It is hand-maintained: edit it by hand and re-run the checker, which
checks the text against a Python model written by the same author, not against GX Works2 and not against the clone.
`head_v0.ladder.txt` is reproducible from it with `check_il_parity.py --draw`. The bench programs `P0` to `P9` under
`head-plc/bench/programs/` are likewise hand-typed instruction lists. The offline model and test scripts that exercised them
are not in the repository (`bench/programs/INDEX.md` says so), so a reader cannot rerun that evidence at all. A clean check on
either file is not a compile.

## 9. Run

From the worktree root (`wt-build`):

```
python3 -I head-plc/ladder/check_il_parity.py              # static checks, scenarios, differential run; exit 0 only if all pass
python3 -I head-plc/ladder/check_il_parity.py --selftest   # 17 mutations of the IL text, each must be caught
python3 -I head-plc/ladder/check_il_parity.py --draw FILE  # redraw the ladder text
python3 -I -m unittest discover -s head-plc/ladder -p 'test_*.py' -v
python3 -I head-plc/ladder/gen_axis_blocks.py              # refuses while axis_pins.json is null (exit 2)
```
