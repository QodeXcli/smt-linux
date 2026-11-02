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

**Hazards of one known interpreter (V8.8 only; a note, section 10).** One third-party firmware tree (Chuanrenji FX3U-IE, version
V8.8, outside this repository, read-only) was read on 2026-11-02. Whether the clone has any tie to it is UNKNOWN (leaning no). If it
had one, `head_v0.il.txt` is **not for the V8.8 family until an opcode sweep and block-operation bench tests pass** on the actual
board. That is INFERRED from a static read of that tree. Nothing was compiled or run, and `head_v0.il.txt` was not changed because of it.

**The maker's documents of 2026-11-02 (DOC and CHAT; section 11).** A 117-page F3U manual, the factory board diagram and channel register table, and five
lines of seller chat arrived. They are paper evidence: nothing was run, no instruction became verified, and no gate passes. They add hazards a ladder
must respect (the limit flags are program bits, ZRN and PLSV have traps, `M8029` is one shared flag), a ramp register that is a time in ms (the options are in
`INTERFACE.md` section 7.1 and none is chosen), and rule R7 (no cyclic writes to retentive registers), which `head_v0.il.txt` breaks today. The record is
`docs/HARDWARE-FINDINGS.md` section 25. `head_v0.il.txt` is not changed by any of it.

Tags: CONFIRMED (with source), INFERRED, GUESS, UNKNOWN, PROPOSAL, CLONE-DEPENDENT. Section 10 also uses SOURCE: a line of the third-party
tree that was re-opened and read, cited as path:line and paraphrased. Section 11 uses DOC (a manufacturer-supplied document or factory image that the owner
states applies to his unit; one scope note, `docs/HARDWARE-FINDINGS.md` section 25.1) and CHAT (a one-line seller answer in a chat). Nothing is tagged MEASURED.

## 1. Files

| File | What | State |
|---|---|---|
| `head_v0.il.txt` | Module A (supervisor) as instruction list: 477 rungs holding 2351 instructions, then one `END` line (not a rung, not counted in the 477; 2352 lines once comments are stripped). About 7300 steps (INFERRED from the FX-series step formula 1 + 2 per 16-bit operand, 1 + 4 per 32-bit operand; the clone's program memory is UNKNOWN). One instruction per line, a comment per rung, the module B insertion point (before `END`), header statements. | PROPOSAL. Standard instructions only. Not compiled. Hand-maintained: see section 8. |
| `head_v0.ladder.txt` | ASCII ladder of the same logic, ending with `|--[END]|`. Axes 0 and 1 are drawn, axes 2 to 15 are listed as repeat ranges. | Redrawn from the IL by `check_il_parity.py --draw`; a test proves the shipped file is that output. |
| `DEVICES.md` | Every D, M, T, X, Y device used. The Z home inputs `X0-X7` are placeholders. | PROPOSAL. A check proves every device the IL uses is listed. |
| `axis_pins.json` | 16 axes, every PUL, DIR, polarity and busy flag, the instruction family, the start timeout and the ramp unit. PUL, DIR and busy flag are FILLED (2026-11-02) from the maker's factory channel table; family, start timeout, ramp unit, every DIR polarity and every ramp register are null. | Pins DOC (the axis-to-header assignment is a PROPOSAL, the busy flags of Y10 to Y17 INFERRED at the +0 position); nothing MEASURED. The null bench facts are UNKNOWN, so the generator still refuses (the refusal lists exactly family, start timeout and the 16 polarities). |
| `gen_axis_blocks.py` | Generator for module B (the clone-dependent motion blocks). REFUSES to emit while anything is null, unless `--guess FILE` fills the nulls (section 7). | Tested against a Python pulse-engine stand-in only. |
| `axis_pins.guess.json` | **Best-estimate file (2026-11-02, later still).** One estimate for every field `axis_pins.json` leaves null, each with a label (DOC, INFERRED, GUESS), a reason and the bench test that replaces it (`settled_by`), plus the four guessed ceilings. Never merged into `axis_pins.json`. | Nothing MEASURED; the generator refuses MEASURED and CONFIRMED in it. Replaced value by value by bench card T18's table T18T |
| `head_v0.guess.il.txt` | **Best-estimate build:** module A with the four `CAP_*` lines set from the guess file, plus module B for 16 axes on the millisecond ramp path (`INTERFACE.md` §7.2), about 11,700 steps (INFERRED, same formula; about 11,600 before the reason-4 rungs of 2026-11-02, review). Two banners list every guessed value. | GENERATED by `gen_axis_blocks.py --guess`; a test proves the shipped file is that output. BENCH ONLY (card T18); not for the head. Not compiled |
| `head_v0.guess.ladder.txt` | Drawing of the best-estimate build. Since 2026-11-02 (review) it carries the IL's BEST-ESTIMATE banner and the note under it, module B's header as written in the IL, and the GUESS, NOT MEASURED note on the `CAP_*` rung; before that it carried no banner. | Redrawn by `check_il_parity.py --draw FILE --source head_v0.guess.il.txt`; a test proves the shipped file is that output |
| `check_il_parity.py` | Python model of the IL subset used, scenario suite, differential run against `host/mock_plc.py`, mutation self-test, ladder redraw. | Runs here. Proves the text against the model, not the clone. |
| `test_gen_axis_blocks.py` | Unit tests for the generator and for module B spliced into module A. | Runs here. |

Module B is BLOCKED on the bench: the pulse instruction family, DIR polarity, start timeout, ramp unit and count readback are
UNKNOWN (PUL, DIR and busy flags now come from the maker's factory table, DOC; the physical pin order and level of the headers
are still UNKNOWN). Until it exists, `M46` (motion body present) stays OFF and module A refuses every MOVE_ABS and MOVE_REL
with RANGE on the first named axis. That is deliberate: a body that cannot move must not pretend to.

**The best-estimate build (2026-11-02, later still)** is the exception, and it is a separate file. On the owner's instruction every
null was filled with its closest estimate in `axis_pins.guess.json`, and `head_v0.guess.il.txt` carries module B with `M46` ON. It is
for the bench only (`../bench/BENCH-FA.md` card T18), its file name and two banners say so (the drawing carries the top banner too,
since 2026-11-02, review), and fitting the PLC to the head stays NO-GO until G0 to G8 pass. `head_v0.il.txt` and `axis_pins.json` are unchanged by it.

## 2. How to enter it into GX Works2

The clone's own programming software is UNKNOWN (the seller may supply something else, or GX Works2 may not accept the board).
The mnemonics are FX3U names, so the steps below assume GX Works2 with project type FX3U. This has not been tried. The maker's manual's own example
connects over serial USB with CPU type FX3U/FX3UC (DOC, p.74); that is where bench card T1 starts, not a proven type for this board. **Never set a keyword,
and never use a write option that asks for one (rule R6):** the strongest kinds are released only by a full memory clear. Never change the address, socket or
serial words from GX Works2 or any tool except as the owner at the bench (rule R8).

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
  start-timeout fault, and since 2026-11-02 (review) a request refused because the channel's busy flag is still ON from an earlier train).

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

**Added 2026-11-02.** The maker's manual (DOC) lists the pulse and positioning instructions by name and, for some, by operand: PLSY (p.21), PLSR, PLSV (pp.58 to
60), DRVI and DRVA (pp.51 to 54), ZRN (pp.43 to 47), DSZR, DVIT, with the 32-bit forms shown only as a `DPLSY` example (p.34) and `DDRVI` (p.51). **PLSY and PLSR operands
are not described** (the manual defers to the original FX3U manual), and the footnotes name `Y0` to `Y7` only as pulse outputs, so whether any of them accepts `Y10` to
`Y17` is not documented and is bench card T16. The manual defines these instructions by its own Chinese labels, so no standard FX3U meaning is assumed (HARDWARE-FINDINGS
25.6). The status of every row below stays UNVERIFIED on the clone.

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
| `DPLSY`, `DDRVI` | module B only, never in `head_v0.il.txt` | UNVERIFIED. Names and a `DDRVI` operand list are in the maker's manual (DOC); PLSY's operands are not; neither is documented above `Y7`. See sections 7 and 11 |
| `DMUL`, `DDIV` | module B on the millisecond path only (the best-estimate build): `t = (1000 x SPEED + ACCEL - 1) DIV ACCEL`. `DMUL` writes a 64-bit product into four words (`D1064` to `D1067`), of which the low 32 bits are used; `DDIV` writes quotient and remainder (`D1068` to `D1071`) | UNVERIFIED. The product fits in 32 bits because module A refuses SPEED above its ceiling and the generator refuses a table where `1000 x speed_hz_max + ACCEL ceiling` reaches 2^31; ACCEL is never 0 (RANGE in module A), so `DDIV` never divides by zero |
| Specials written by module B (best-estimate build only) | `M8338` held ON every scan; per move the channel words `+2`, `+3`/`+4`, `+8`, `+9` (for Y0 `D8342`, `D8343`/`D8344`, `D8348`, `D8349`); on an abort the `+9` flag (`M8349` for Y0), released by the next move of that axis; the busy flags read, including in the request scan, where a busy flag already ON refuses the move (reason 4, since 2026-11-02, review) | UNVERIFIED on the clone. Layout DOC for Y0 to Y7, INFERRED for Y10 to Y17 (HARDWARE-FINDINGS 25.3). The Y4 and Y6 blocks overlap the span rule R8 keeps untouched (`D8410` to `D8419`, `M8438`, `D8438`; 25.4 gives `D8410` to `D8416`, `M8438` and `D8438` to COM2, `D8419` scope unstated); each written word is read back in the same scan, and moves on axes 4 and 6 are refused by `../tools/plc_bench.py` under rule R8 (section 7). `head_v0.il.txt` itself still uses `M8000` and `M8002` only |
| `DRVA`, `PLSV`, `ZRN`, `DSZR`, `DVIT` | not emitted by the generator and not in any file here | UNVERIFIED. Documented by name and operands (DOC) with the hazards of section 11. Any ladder draft that uses them is a draft that is never compiled here |

**Family warning (V8.8 only).** In the one known interpreter, `BMOV` and `ZRST` on `D` registers change behaviour after a `K#M`, `K#Y` or `K#X`
digit-group operand has run, and an instruction the interpreter lacks is skipped without a visible flag (section 10). Every row above stays
UNVERIFIED for the clone. `head_v0.il.txt` is **not for the V8.8 family until an opcode sweep and block-operation bench tests pass**. The
effect on `head_v0.il.txt` is INFERRED from a static read; nothing was run.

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

**In the best-estimate build** (`head_v0.guess.il.txt`) the four `CAP_*` lines already hold non-zero values: `gen_axis_blocks.py --guess`
put the guessed pulse-engine ceilings of `axis_pins.guess.json` there (200,000 pulses/s and 4,000,000 pulses/s² for Z and R), each line
marked `GUESS from axis_pins.guess.json, NOT MEASURED`. They are not measurements, they are not what Z or R can survive, ARM succeeds
with them, and they are never copied into `head_v0.il.txt`. That file is generated: change the guess file and regenerate, never edit it.

## 7. Module B

`python3 -I gen_axis_blocks.py` prints module B, or refuses. It refuses (exit 2, nothing on stdout, nothing written) while the family,
the start timeout, or any axis's PUL, DIR, DIR polarity or busy flag is null or invalid (and, for DRVI, the ramp unit and register),
and when two axes would share an output, a pin is one of the valve outputs `Y40-Y47`, a busy flag falls in `M0-M499` or on
`M8000`/`M8002`, or the table was written for another layout id. It never writes `axis_pins.json`; `--out` naming the pins file, the
regmap or the splice source is refused, and so is any `--out` that already exists (the file is created exclusively, so the IL, the
drawn ladder and `DEVICES.md` cannot be overwritten by a slip in the command line). To splice into a copy of the IL: `--splice-into head_v0.il.txt --out NEW.il.txt`.

- `PLSY` is a FIXED-RATE TEST BODY. ACCEL is not honoured. That deviates from INTERFACE section 7, and is for bench measurement only. Its operands are not described in the
  maker's manual (DOC), so the generated operand order is still the author's knowledge of the FX3U, UNVERIFIED.
- The direction output of a channel is Y(n+0o20) for pulse Yn (DOC, the factory diagram). The manual's own examples ("Y0 direction Y2") are for 4- and 8-channel models and
  are never copied into this ladder. Which axis sits on which header is the owner's wiring decision (a PROPOSAL in `axis_pins.json`).
- `DRVI` is emitted for two ramp units. With `ramp_reg_unit = "pulses_per_s2"` the ACCEL word is copied into one 32-bit register
  per axis (no conversion). With `ramp_reg_unit = "ms"` (added 2026-11-02, later still) the generator writes option A of
  `INTERFACE.md` section 7.1, as section 7.2 describes: per move `t = ceil(1000 x SPEED / ACCEL)` ms into both ramp words of the
  channel block, `SPEED` into its maximum-speed word, 0 into its base speed, read back in the same scan, and a move outside the
  ranges refused as a pulse-engine fault with a reason code in `D1100+a`. For "ms" the table must also give `ramp_time_ms_min` and
  `_max`, `speed_hz_min` and `_max`, `count_abs_max`, `ramp_enable_flag` (an `M8xxx` special or false), `abort_stop_flag`, and per
  axis a `d_block` whose digits equal the busy flag's and a `ramp_reg` equal to `d_block + 8`. **This clone's ramp registers are
  times in milliseconds** (DOC). `axis_pins.json` keeps all of these null, so the canonical run still refuses; **option A is not
  chosen for the head**, and that choice still waits for the bench (T5, T15, T7). Never put `D8348` into `ramp_reg` with the
  pulses/s^2 unit (since 2026-11-02, review, the generator refuses a `ramp_reg` in `D8000` to `D8511` under that unit, and `--guess`
  refuses to mix the guess file's millisecond-path `d_block` or `ramp_reg` with any unit other than "ms"). DDRVI drives DIR itself with the FX3U convention (ON = positive), so `dir_positive_on` must be true.
- **A channel still busy from an earlier train (added 2026-11-02, review).** An abort clears the axis's BUSY bit in module A at
  once, but opening the drive contact is a decelerated stop (DOC), so the channel's busy flag can still be ON when the next request
  of that axis arrives, and no positioning instruction starts on a channel whose busy flag is ON (DOC). As first generated, module B
  could take that flag for the new move's start and report the old train's end as FIN. Every family and unit now refuses a request
  whose channel busy flag is already ON in the request scan, as `PFAULT` (PULSE_ENGINE). On the "ms" path the reason word
  `D1100+a` gets 4 (`REASON_BUSY`; a request already refused for range keeps 1); the PLSY and pulses/s^2 paths keep no reason word.
  On every path the pulse-seen latch is set only outside the request scan (its rung carries `ANI` of the REQ coil), because the
  drive rung is OFF in that scan. This is the generator's behaviour, written by the same author as its tests; how long a channel
  stays busy after an abort is a bench question (T8, T15).
- **Axes 4 and 6 and rule R8 (added 2026-11-02, review).** On a move of channel Y4 the "ms" path writes `D8412`, `D8413` (32-bit,
  so `D8414` too), `D8418` and `D8419`, and on a move of Y6 it writes `D8438` (and `D8432` to `D8434` and `D8439`, outside the span). Those named first lie in the span rule R8 keeps untouched
  (`D8410` to `D8419`, `M8438`, `D8438`): HARDWARE-FINDINGS 25.4 names `D8410` to `D8416` as RS2 channel-2 registers, lists
  `D8419` with its scope unstated and gives `D8438` to COM2 as an error code; `D8418` is not named there. Rule R8 allows no COM2
  setting until the bench shows what those words hold. Until hamed resolves the collision (T15-14) and
  changes R8, `../tools/plc_bench.py` refuses moves on axes 4 and 6 and the generated build is not used to move them. The
  generator still emits the rungs for both axes; nothing in the ladder refuses those moves.
- **Best-estimate build (`--guess FILE`).** `python3 -I gen_axis_blocks.py --guess axis_pins.guess.json --splice-into head_v0.il.txt
  --out head_v0.guess.il.txt` fills **only** the nulls of `axis_pins.json` from the guess file (a value in `axis_pins.json` always
  wins), refuses a guess file without its "BEST ESTIMATE" mark, with an unknown key, a missing label, reason or `settled_by`, or a
  label of MEASURED or CONFIRMED, replaces the four `CAP_*` lines (only while they read `K0`), prints a banner of every guessed value
  at the top of the file and of module B, and refuses an `--out` whose name lacks `.guess.`. Without `--guess` nothing changes.
- Known limits, also printed in the generated header: a move that finishes in less than one scan may never show its busy flag
  and is then reported as a pulse-engine fault by the start timeout; for PLSY, DIR is set one scan before the first pulse and whether that
  is enough setup time for the drive is UNKNOWN; for DRVI no rung writes DIR, DDRVI drives it when it starts, and the DIR-to-first-pulse
  setup time is the clone's (UNKNOWN; the per-family wording since 2026-11-02, review); how a stop ends the pulse train is the clone's behaviour (UNKNOWN).
- The busy flags now in `axis_pins.json` are `M8xxx` specials from the factory table (DOC, not monotonic: `M8340` ... `M8290`).
  `check_il_parity.py` allows only `M8000` and `M8002` and wants device numbers linear in the axis index. **Relaxed deliberately
  on 2026-11-02, later still, and only when asked:** `static_checks(..., b_specials=SET)` keeps the old rule for every rung outside
  module B (only `M8000` and `M8002`, no `D` above 1199) and allows, inside module B rungs, exactly the specials the table names
  (busy flags, block words, `+9` flags, the ramp flag). Since 2026-11-02 (review), module B is the rungs between the
  `;@B_INSERT_BEGIN` and `;@B_INSERT_END` markers, chosen by position, never by the letter of a rung id: a rung labelled `Bnnnn`
  elsewhere gets the strict rules and is reported. With no set, the checks are what they were. The best-estimate tests pass the
  set built from the guess table and run the build on a model with those specials (`MsPulseInterp` in `test_gen_axis_blocks.py`);
  the older model runs keep using invented flags (`M600+a`).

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
python3 -I head-plc/ladder/gen_axis_blocks.py              # refuses while a required value in axis_pins.json is null (exit 2)
```

Regenerate the best-estimate build after any change to `axis_pins.json` or `axis_pins.guess.json`. The IL file embeds the sha256 of
both inputs in its banner, and the drawing carries a copy of that banner; a test fails if the IL differs from what the generator makes
from the committed inputs, or if the drawing differs from a redraw of the IL (corrected 2026-11-02, review: this sentence first said
that both files embed the input hashes, which the drawing did not). From `head-plc/ladder`:

```
rm -f head_v0.guess.il.txt head_v0.guess.ladder.txt
python3 -I gen_axis_blocks.py --guess axis_pins.guess.json --splice-into head_v0.il.txt --out head_v0.guess.il.txt
python3 -I check_il_parity.py --draw head_v0.guess.ladder.txt --source head_v0.guess.il.txt
```

## 10. Hazards of one known interpreter (V8.8 only)

**Read section 11 first for this unit.** What the maker's documents say about this board is in section 11 (DOC). This section stays V8.8 only, and where the two disagree for
this unit the DOC value is the working assumption, untested.

Status: a NOTE, not a rule change. Source: one third-party tree (Chuanrenji FX3U-IE, version V8.8). It is outside this repository,
read-only, and cited here as path:line under its `users/` and `MOD/` folders, paraphrased. Whether the clone runs anything of that
lineage is UNKNOWN (leaning no). Every effect on `head_v0.il.txt` below is INFERRED from a static read. Nothing was compiled or run, and
`head_v0.il.txt`, the ladder drawing and `DEVICES.md` rows were not changed for any of it. This section states no program-size cap.

### 10.1 Sticky bit-group flags

- **Mechanism (SOURCE, V8.8 only).** The interpreter keeps three 8-bit globals, `Flag_bit` (starts at 0xFF), `Transfer_bit` and
  `Transfer_bit1` (`users/ladder.c:68`). Reading a `K#M`, `K#Y` or `K#X` operand sets `Flag_bit` to 0 (`ladder.c:688`, `734-741`) and
  `Transfer_bit1` to 1 (`ladder.c:1022-1025`); writing such a target sets `Transfer_bit` to 1 (`ladder.c:828-836`).
- **Nothing clears them (SOURCE, V8.8 only).** The only assignments to `Transfer_bit` and `Transfer_bit1` are the sets above. `Flag_bit` goes
  back to 0xFF only in a few compare-type instructions (`ladder.c:2435-2646`, for example `ZCP` and `TCMP`) and in `MEAN` (`ladder.c:2895`).
- **Effect on `ZRST` (SOURCE for the branch, INFERRED for the consequence).** `ZRST` clears the range as bits when `Flag_bit` is 0 and as
  16-bit words otherwise (`ladder.c:1718-1734`, the test at 1725). After any digit-group operand has run, a `ZRST` on `D` registers may clear
  the wrong thing.
- **Effect on `BMOV` (SOURCE for the stride, INFERRED for the consequence).** `BMOV` advances source and target by 16 address units per
  element when the corresponding flag is set and by 2 otherwise (`ladder.c:2324-2349`, the test at 2336-2347). After a digit-group operand
  has run, a `BMOV` between `D` registers may read or write cells other than the ones named.
- **Effect on `head_v0.il.txt` (INFERRED from a static read; nothing run).** The ladder uses digit groups from line 73 on
  (`MOV K0 K2Y40`, `MOV K2Y40 D621`, then `K4M..` moves in rung R0011 every scan). Whichever of lines 73 and 78 runs on the first scan runs
  before `BMOV D140 D420 K28` and `BMOV D210 D500 K96` (lines 92-93, rung R0010, every scan), and every `ZRST` on `D` registers after
  line 78 (for example `ZRST D650 D665`, line 2032). On this interpreter those copies and clears would not do what the text says.
  On the first scan after power-up the first-scan `ZRST` lines 28-54 come before any digit group. After a STOP to RUN they would not, because
  nothing in that tree clears the flags (INFERRED).
- **The bench kit has the same pattern (INFERRED).** `programs/P2_input_echo.il.txt` reads `K4X0`, `K4X20`, `K4X40` and `K2X0` every scan
  and later runs `ZRST D3 D6` (rung R0006). On this interpreter that clear would act on bits, and the change counters read in card T1B
  (T1B-18) would not be cleared. Not changed here.

### 10.2 An unsupported opcode is skipped, without a visible flag

- SOURCE (V8.8 only): the opcode switch ends in a default branch that calls the error routine and moves on by exactly **one** word
  (`ladder.c:6169`). The line in that routine that would set the error relay is commented out (`ladder.c:148`), so no `M8065` is set.
  The routine writes the error id and the step into `D8067`, `D8068` and `D8069` once, while `D8068` is still 0, and clears `D8012`
  (`ladder.c:146-153`).
- INFERRED: the operand words of the skipped instruction are then read as if they were opcodes, so one missing instruction can derail
  everything after it. The program keeps running.
- Which instructions of `head_v0.il.txt` that interpreter implements was not checked here (UNKNOWN). The sweep in 10.5 settles it on the
  actual board.

### 10.3 Retention classes per range

Same source as `INTERFACE.md` section 10.2 (SOURCE, V8.8 only: `users/PLC_Other.C:298-325`, `users/PLC_Dialogue.h:73-98`,
`users/ladder.c:6570-6597`). A STOP clears `D0-D199`, `D601-D7999` and `M0-M511` and leaves `D200-D600` and `M512-M1535` in RAM. Power-loss
retention in that tree needs FRAM and a power-fail save (`users/PLC_CONF.H:22`, `MOD/bsp_timer.c:287-323`; UNKNOWN for the clone).
The first-scan relay `M8002` pulses again on every STOP to RUN (`users/ladder.c:6213`, `6339-6343`, `6557-6558`; SOURCE). For
`head_v0.il.txt`: the first-scan rungs already zero `M0-M499` and `D400-D1199`, so the private words are re-initialised on every run-start. If the clone behaved like that tree,
the published words below `D200` would read zero after a STOP; the host rules in `INTERFACE.md` section 10.2 already cover that.

### 10.4 Input polarity and output refresh

- SOURCE (V8.8 only): `X0` to `X13` (octal) are filtered as active when the pin reads high, `X14` to `X24` as active when it reads low
  (`users/PLC_IO.C:226-248`). The polarity of this board's inputs is UNKNOWN until bench card T1B. The raw image of `X0-X7` is published
  and never interpreted by this ladder, so nothing here depends on it.
- SOURCE (V8.8 only): the output refresh drives pins for `Y0` to `Y17` (octal) only, the lines for `Y20` onward are commented out
  (`users/PLC_IO.C:269-311`, `users/PLC_IO.h:176-192`), and no `Y40` to `Y47` text appears in that tree's C and H files (a search). That
  is true of V8.8 only and is not a fact about the clone: see `DEVICES.md` section 7.

### 10.5 The rule that does not depend on any match

Do not trust any block operation on the clone, whether or not it belongs to a known family, until it has been tried on the actual board.
Use the real instruction order, not an isolated rung:

1. Put distinctive patterns in the source and neighbouring cells (a different value in every word, including words just outside the range).
2. Run a digit-group operand first (a `MOV` with `K2Y40` as target, one with `K4M` as source, one with `K2X0` as source), then the block
   operation, in the same order as `head_v0.il.txt` does.
3. Read back every cell of the range and the cells on both sides of it, after the first scan and again after STOP to RUN.
4. Do this for `ZRST`, `BMOV`, `FMOV` and `DMOV`.
5. Add an opcode sweep: one rung per instruction family that `head_v0.il.txt` uses, each setting a marker word only if it executes, with a
   value that proves the result. An instruction that is skipped silently shows up as a marker that never appears.

Until that passes, a result from a block operation on the clone is not evidence. The bench kit's own programs P2 and P3 do not settle it:
P2 has the digit-group pattern (10.1) and P3 clears words with no digit group before it.

## 11. What the maker's documents say a ladder must respect (DOC and CHAT, 2026-11-02)

Status: paper evidence only. **Nothing here was compiled, run, measured or sent, no instruction on this board is verified by it, and no gate passes.** Source:
`docs/HARDWARE-FINDINGS.md` sections 25.3, 25.4 and 25.7, which carry the page numbers of the manual and are not copied here. Device layout is in `DEVICES.md` section 8.
`head_v0.il.txt` and `head_v0.ladder.txt` are not changed by this section; a ladder that would use any of it is a draft that this repository never compiles.

### 11.1 Limit flags are program bits

The forward and reverse limit flags of a channel (offsets +3 and +4 of its block) are M bits. The manual never says that a physical input feeds them, and no file in this
repository wires one. **Expected, and to be confirmed at bench T16: an input reaches a flag only through a rung that copies it.** So any ladder that wants a limit
stop must copy the sensor into the flag itself, every scan, from an input whose polarity is known (T1B). Three consequences, all DOC:

- the stop is a **deceleration** (immediate only for PLSV without ramps) and sets `M8329`, so a travel limit that is hit at speed is overrun by the deceleration distance;
- `M8029` is not named for it, and that it stays off is INFERRED, so completion logic must not rely on `M8029`;
- a copy rung is an interlock inside an uncertified device with opaque firmware. **It is not a travel limit,** and no controller or drive enforces one on any axis of this
  machine. The Z limit words of the contract stay a host-side duplicate.

### 11.2 Completion, abort and BUSY

- `M8029` is one instruction end flag shared by all channels. A contact switched OFF in the middle of a move gives a decelerated stop and `M8029` does **not** operate; a
  ladder that waits on `M8029` never sees an abort. Use the per-channel BUSY flag (offset +0) with a timeout.
- While a channel's BUSY is ON, no positioning instruction naming that output can start, even with its contact OFF; the instruction cannot be started again until the
  deceleration is over. After a PLSV frequency of zero, wait for BUSY OFF and then one more scan.
- Operand changes during a move are ignored until the next drive. An edit made in RUN that changes the ON state of a positioning block decelerates that axis to a stop:
  no in-RUN edit while an axis moves.
- The output buffer: ordinary Y results reach the pins at the end of the scan, and the manual does not say whether pulse outputs bypass it, so the latency of a stop
  through the scan is UNKNOWN (T8).

### 11.3 PLSV

PLSV has a signed frequency and no pulse count. **Never change the sign of the frequency while pulsing.** To reverse, set the frequency to zero, wait until the axis has
stopped, then change the sign. **BUSY going OFF does not mean the axis has stopped:** the pulses stop and BUSY goes OFF while the motor may still be turning. With `M8338`
OFF a frequency change takes effect with no ramp. `M8338` is one flag for all channels, so clearing it for one axis clears it for all. The manual's own wording for a sign
change under way includes damage to the machinery. A counted move (`MOVE_ABS`, `MOVE_REL`) needs an instruction that takes a pulse count, so PLSV is not the body for it (PROPOSAL).

### 11.4 ZRN and DOG

ZRN stops from creep speed **without deceleration**, so the creep speed must be low and the stop point moves with the creep and
return speeds. Only `X0`, `X1`, `X4` and `X5` are fast DOG inputs; a DOG on any other input is handled in the scan, so the DOG must stay ON long enough for the axis to slow
to creep speed and the result depends on the scan time. DSZR cases 3 and 4 run onto or start on a limit switch as part of normal homing, which a Z or R axis would meet by
design. The ZRN mode digit and the offset register are not documented for `Y10` to `Y17`, so no ZRN offset is used on them, and `HOME` stays RESERVED (gate G8).

### 11.5 Retention and the ladder (rule R7)

`head_v0.il.txt` writes the published words and many private words during every scan, and the first-scan rungs rewrite `M0` to `M499` and `D400` to `D1199` at every run start.
The maker's documents call `D200` to `D7999` retentive Flash and give no write timing or endurance, so this is an **open conflict with rule R7** (`DEVICES.md` section 8.3 has
the table). It is recorded and not fixed: the fix waits for bench T17, which names the volatile ranges. The bench programs P0, P2, P3 and P6 count into D cells every scan, so
they run bounded only. No soak starts on a real board before T17.

### 11.6 What this section does not do

It does not verify an instruction, does not choose a ramp conversion, does not fill `family`, `start_timeout_ms`, any `dir_positive_on` or any `ramp_reg`, and does not claim
a safety function. The standing residuals are unchanged: single-channel E-stop that needs a person, no external device monitoring, no guard interlock, no enforced travel
limit, `UnverifiedRotationFeedback` active, Y1/Y2 racking undetected, the vendor boards acknowledge nothing, Z height is a belief, the head leg of every software stop reaches
no device, and the PLC is an uncertified device with opaque firmware and unauthenticated Ethernet.
