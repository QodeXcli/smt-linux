# Bench programs: index

**Status: NOT COMPILED, NOT RUN. UNVERIFIED ON THE CLONE.** The PLC (listed as "F3U48-30-16H-4AD-2DA-2T-USB-Ethernet", bought
2026-11-01) is DECIDED, NOT FITTED, NOT POWERED. No PLC and no GX Works2 existed where these files were written. Nothing here has been
entered into GX Works2, downloaded or run on any PLC, including the clone.

These programs exist to PRODUCE facts nobody has yet (what the clone does at STOP, what its pulse engine does, how fast it scans). They
are not a design for the head, and they claim no safety function. The standing residuals are unchanged: single-channel E-stop that needs a
person, no external device monitoring, no guard interlock, no controller-enforced travel limit. The PLC is an uncertified device with opaque
firmware.

Procedure cards, the order of work and the results sheet are in Persian: `../BENCH-FA.md` and `../RESULTS-FA.md`. This file is the English
reference for what each program is, what it touches and how it can go wrong.

Tags used in the program files: CONFIRMED (with source), INFERRED, GUESS, UNKNOWN, CLONE-DEPENDENT. Nothing in the program files is
CONFIRMED on the clone. Every line whose meaning depends on the clone is marked CLONE-DEPENDENT.

## What "evidence" exists, and what it is worth

- Each program was run, offline, on a small Python model of FX3U instruction-list semantics, written by the same author as the programs.
  A passing run proves only that the text behaves as the author intended under the author's model of FX3U. It says nothing about the
  clone, GX Works2 or any real PLC.
- Static checks also ran on the text: header present, no non-ASCII and no em or en dash in the program files, ladder sketch devices match
  the instruction lines, only an allow-listed set of mnemonics, digit groups start at multiples of 8, special devices are never written,
  executable programs never touch Y0-Y37, templates carry no executable line, and every pulse program has a hard bound.
- Thirteen deliberate mutations of the program text (a removed clamp, a removed cap timer, an abort that does not drop the drive, a wrong decode, an
  executable line in a template and so on) were each caught by those checks or by the model.
- **The model and the test scripts are NOT delivered with this kit.** They live only in the author's scratch area. A reader of this
  repository cannot rerun them. Treat the statements above as a claim by the author, not as something this repository proves.

## Programs

| Program | File | Purpose | Card | Kind |
|---|---|---|---|---|
| P0 | `P0_smoke.il.txt` | connect, download, RUN: a scan counter and a blinking M0. Touches no Y | T1 | executable |
| P1 | `P1_output_walk.il.txt` | walk Y40-Y75 one at a time, or hold one by hand | T3, T11 | executable |
| P2 | `P2_input_echo.il.txt` | copy X0-X57 into D0-D2, remember every bit ever ON | T1B | executable |
| P3 | `P3_scan_retention.il.txt` | scan time two ways, retention of D and M cells | T2 | executable |
| P4 | `P4_pulse_probe.il.txt` | one bounded pulse train on one candidate pin | T4, T5 | template |
| P5 | `P5_count_readback.il.txt` | P4 plus a pulse-count readback comparison | T5 | template |
| P6 | `P6_all_axes_burst.il.txt` | up to 16 bounded pulse trains, with start delays, repeats, one abort | T6, T7, T8, T10 | template |
| P7 | `P7_stop_mid_move.il.txt` | long bounded train that is stopped in the middle and the pulses after the stop are compared | T8 | template |
| P8 | `P8_eth_while_pulsing.il.txt` | 16 axes pulsing while `tools/plc_probe.py` measures latency; torn-write check counter | T9 | template |
| P9 | `P9_boot_to_safe.il.txt` | fixed pattern on Y40-Y75 across 20 power cycles, plus a bounded scan overrun | T3, T12 (hardware part) | executable |

**Additions beyond the nine programs the plan listed:** P0 (a smoke test the plan did not list, needed so that T1 has a program to
download), the scan-overrun block merged into P9 (instead of a separate program), and card T1B with P2 for the inputs. Card T11 reuses P1.

### Executable versus template

Executable programs (P0, P1, P2, P3, P9) can be entered as they stand (after stripping comments, see below). They never write Y0-Y37 and
never drive anything but the PLC's own terminals.

Template programs (P4 to P8) have **no executable line on purpose**. Every instruction line starts with `;TPL `, so the file is an
empty program until a person fills it. The reason is that the pulse pins of the board are UNKNOWN: no manual naming them exists. A
template that still carries a `<<TOKEN>>` in a code line is expected to be refused by GX Works2 (an invalid operand; UNVERIFIED, no GX Works2
was available), and that is the intent: it should fail loudly and not silently drive a wrong pin. The check that matters is the `grep -c '<<'`
that must print 0 before anything is downloaded.

How to fill (details and a worked shell loop in `../BENCH-FA.md` section 12.2):

1. `sed -e 's/^;TPL //'` removes the prefix, and `-e 's/<<TOKEN>>/value/g'` fills each token, in one pass.
2. `sed -e 's/;.*$//' -e '/^[[:space:]]*$/d'` strips comments and blank lines (same step as `../../ladder/LADDER-README.md` section 2).
3. `grep -c '<<'` on the result must print 0.

| Program | Tokens |
|---|---|
| P4 | `<<PULSE_Y>>` `<<DIR_Y>>` |
| P5 | `<<PULSE_Y>>` `<<RB_LO>>` `<<RB_CLEAR>>` (a full instruction line, for example `DMOV K0 D8140`) |
| P6 | `<<PUL_00>>`..`<<PUL_15>>` and `<<DIR_00>>`..`<<DIR_15>>` |
| P7 | `<<PULSE_Y>>` `<<RB_LO>>` `<<RB_CLEAR>>` |
| P8 | `<<PUL_00>>`..`<<PUL_15>>` and `<<DIR_00>>`..`<<DIR_15>>` |

The axis numbering of P6 and P8 (axes 0-7 = Z1-Z8, axes 8-15 = R1-R8) is only a convention of this kit.

## Per-program reference

### P0: smoke test

- **Does:** D0-D1 counts scans, T0 makes a one-second tick, D2 counts seconds, D3 is its low bit, M0 follows D3 (it blinks). D0 is the
  word `tools/plc_probe.py` reads at address 0, and M0 the bit it reads.
- **Touches:** no Y point. Only D and M.
- **Risk:** none beyond the download itself, which overwrites whatever program the seller put on the board. Read the existing program
  first (card T1, row T1-04).
- **CLONE-DEPENDENT:** M8000, the 100 ms timer unit, `DINC`, `WAND`, the compare contact.

### P1: output walk

- **Does:** with M10 written to 1 once, D40 runs 1..30, one second per step, then everything goes OFF and M10 clears itself. One pass is the hard
  bound, but only while M10 is a one-shot write (see "What start means" below). M11 holds the step, M12 aborts. With M10 OFF, writing D40 = n holds output n ON (1-8 = Y40-Y47, 9-16 = Y50-Y57, 17-24 = Y60-Y67,
  25-30 = Y70-Y75, octal). D40 = 0, the value of a cleared memory, lights nothing. If the clone retains D40 (card T2), the last written output lights at the next RUN: write D40 = 0 before STOP or power-off.
- **Touches:** only Y40-Y75, one at a time. Never Y0-Y37.
- **Risk:** put only a test resistor or a LED with its resistor on Y40-Y75. The output polarity (sink or source), the per-point and
  per-group current rating, and whether the outputs have a clamp are UNKNOWN. No coil without a flyback diode (card T11). The listing says 28
  outputs and the silk shows 30: steps 29 and 30 may light nothing.
- **CLONE-DEPENDENT:** output numbering, `PLS`, `RST`, the timer unit.

### P2: input echo

- **Does:** D0 = X0-X17, D1 = X20-X37, D2 = X40-X57 (octal numbering, bit n is the n-th point). M0-M7 copy X0-X7. D3-D5 hold every bit ever
  ON (M10 clears them), D6 counts scans in which an echo word changed (contact chatter).
- **Touches:** no Y point.
- **Risk:** the input circuit (sink or source, voltage, threshold, S/S terminal) is UNKNOWN. Apply only current-limited test voltages and never
  more than 24 V until the maker states the rating. No machine sensor is connected.
- **CLONE-DEPENDENT:** `K4X0` as a MOV source, whether X40-X57 exist.

### P3: scan time and retention

- **Does:** scan time two ways: copies of D8010-D8012 (unit 0.1 ms) into D10-D12, and scans per second in D16-D17 (scan time = 1000 ms /
  D16). Retention: counters D20, D150, D500, D1100 and flags M20, M520, M1100 count up or set after RUN, a boot counter D200 increments
  per boot, and at the first scan the program copies the cells into D60-D63 and D70-D72 BEFORE touching them. D30 = 1234 proves that the
  first-scan relay M8002 worked. If it did not, the snapshot is void.
- **Touches:** no Y point.
- **Risk:** none. A device number the clone does not have is refused at download: delete that line and write "not available" on the results sheet.
- **CLONE-DEPENDENT:** M8002, D8010-D8012, the device ranges (general, latched, far latched are FX3U-style guesses).

### P4: single-axis pulse probe (template)

- **Does:** one `DPLSY` (frequency D70-D71, count D72-D73, pin `<<PULSE_Y>>`) per M10 run, with `<<DIR_Y>>` following M11. Defaults 2 Hz and 10
  pulses (5 s, visible on a LED), M10 OFF, so nothing pulses until asked. D80 counts finished runs, D81 aborts, D82 cap timeouts.
- **Hard bounds:** count 1..1,000,000 and frequency 1..400,000 Hz are clamped every scan (a count of 0 means endless on an FX3U `PLSY`, so it is never
  allowed), a 60 s cap timer, M12 abort (the drive point drops in the same scan), the RUN/STOP switch. One run per M10.
- **Touches:** the one pulse pin and the one direction pin you filled in. Nothing is connected to the header except a measuring instrument.
  LED loads on a header only after the static level was measured at 5.5 V or less.
- **Risk:** the header level is UNKNOWN. Never 24 V on a header pin. Scope ground clip only to board 0 V.
- **CLONE-DEPENDENT:** `DPLSY` operand order (S1 frequency, S2 count, D pin), M8029 "instruction finished", which Y points can pulse.
  **Variant B** (a vendor ramp instruction) is a separate copy of this program, not included: the ramp instruction is unknown.

### P5: count readback (template)

- **Does:** P4 plus the readback register the seller names (`<<RB_LO>>`). `<<RB_CLEAR>>` clears it at every start. D90-D91 show the live
  readback, D94-D95 the readback at the end of a run, D92-D93 the difference (commanded minus readback), M30 latches a mismatch.
- **Purpose:** the count captured by an external counter or analyser is the reference. The readback is what is under test. A readback that
  equals the command but not the capture is a commanded count, not a measured one.
- **Risk:** as P4. A wrong readback address may refuse at download (good) or read a meaningless word (bad: check against the capture).
- **CLONE-DEPENDENT:** the readback register and its clear method (the FX3U `D8140` style is from memory and may not exist).

### P6: all axes burst (template)

- **Does:** up to 16 axes. Per axis a (0..15) the table starts at D1000 + 8a: +0/+1 frequency (Hz, 32 bit), +2/+3 count (32 bit), +4 start
  delay in 100 ms units. Defaults for every axis: 2 Hz, 10 pulses, delay 0 (reset at every first scan). D60 enable mask (default 1), D61
  direction mask, D62 burst window in 100 ms units (default 100, clamp 1..6000), D63 extra repeats (default 0, clamp 0..5000, 2 s gap).
  D64 counts bursts and its low byte is shown on Y40-Y47, D65 counts aborts, D200 is a boot counter. M10 starts, M12 stops every axis in that scan.
- **Window rule:** choose D62 above delay + count / frequency + 2 s, or the burst is cut off and the exact-count rule of card T6 is void.
- **Hard bounds:** count 1..1,000,000, frequency 1..400,000 Hz, window, repeats, M12, the RUN/STOP switch.
- **Touches:** the 32 pins you fill in, plus Y40-Y47 (burst counter byte). Nothing connected to the headers except instruments.
- **Risk:** as P4, times 16. Entering about 370 lines by hand is error-prone: start with axes 0 and 1 and add the rest by the same pattern.
- **CLONE-DEPENDENT:** whether 16 `DPLSY` run at once, any aggregate cap, M-device bank (`K4M304`) ranges, the timer unit. The burst clock is a
  self-resetting 100 ms timer whose period is 100 ms plus one scan, so delays and windows run a few percent long.

### P7: stop in the middle (template)

- **Does:** P5 with defaults of 10 kHz and 200000 pulses (20 s). Stop methods: M12 by hand, a self-abort at count D74-D75 (0 = off), or the
  RUN/STOP switch. D96-D97 = readback in the scan in which the stop was seen. D90-D91 keeps updating after the stop.
- **Purpose:** count the pulses after a stop. Pulses after stop = captured total minus D96 (valid only if the readback was shown equal to the
  capture in card T5).
- **Risk:** as P4. Do not generalise "pulses after stop" to "the axis stops at once".
- **CLONE-DEPENDENT:** as P5, plus when the drive point drops relative to the scan.

### P8: Ethernet while pulsing (template)

- **Does:** P6 reduced: table D1000 + 8a with frequency and count only (defaults 10 kHz and 600000 pulses = 60 s), D62 window default 600 (clamp
  1..3000, 5 minutes), count clamp 1..4,000,000. While it runs, `tools/plc_probe.py latency` and `connections` measure the Ethernet side. D0
  grows every scan: two reads of D0 and the time between them give the scan rate during pulsing.
- **Torn-write check:** D100 and D101 are a pair that a writer must always write as one block (A, NOT A). Each scan D100 XOR D101 = 0xFFFF is
  checked, D103 counts violations and D104 counts checks. **The writer is NOT part of this kit** (`plc_probe.py` is read-only), so the
  card row stays NOT TESTED and D103 stays 0.
- **Touches:** the 32 pins you fill in. No Y40-Y75 point is written.
- **Risk:** as P6. The Ethernet NIC of the PLC stays isolated permanently, not only for first contact.
- **CLONE-DEPENDENT:** everything about the Ethernet protocol, the number of connections and how a request is served.

### P9: boot to safe

- **Does:** holds a fixed pattern on Y40-Y75 so every point's behaviour at power-up, RUN to STOP, STOP to RUN, Ethernet unplug and a scan
  overrun can be seen. D50 = 0 (default, and the value of a cleared memory): points whose last octal digit is even (Y40 Y42 Y44 Y46 Y50 ...
  Y74) are ON, odd ones OFF. D50 = 1 all ON, D50 = 2 all OFF, anything else all OFF. D200 is a boot counter.
- **Scan overrun (bounded):** only after card T2 showed that D55 is not retained and that M8002 works. Writing D55 = n runs n x n loop passes in
  one scan, once per write. D55 is clamped to 3000 (9 million passes) and resets to 1 at the first scan and after the block. A PLC with no
  scan watchdog simply stays busy for the length of the overrun: that is also an answer.
- **Touches:** only Y40-Y75. Never Y0-Y37.
- **Risk:** test loads only (LED with resistor). The overrun may leave outputs in an unexpected state. No valve, driver or motor.
- **CLONE-DEPENDENT:** M8002, the scan watchdog, outputs when the CPU faults.

## What this kit does NOT test

- The writer for the torn-write pair (needs a tool that can write).
- A remote RUN that must not energise outputs or pulses (needs a tool that can send RUN).
- The 32-word and 125-register request caps (the probe reads one word).
- Independent ramps per axis (needs the maker's ramp instruction, Variant B).
- Anything about the stop path of the host (card T13, blocked until the host integration exists).
- Anything with a real driver, motor, valve or sensor attached (card T14 only starts after gates G0 to G2).

## What start means

In every program header and in `../BENCH-FA.md` section 12.1 step 9, "start" means **write 1 into M10 once** (Device test, Modify device value; menu
names UNVERIFIED). Do not use a forced registration of inputs or outputs, or anything else that holds a value against the program. Such a hold
defeats `RST M10`: P1 then repeats its walk, and the ABORT bit cannot clear M10, so the one-pass hard bound of P1 and the one-run-per-M10 rule
of P4 to P8 are void. If a run repeats, cancel the force and write M10 = 0 (and D40 = 0 for P1). P1 is not made edge-triggered in this
revision: the programs rely on the operator following this rule.

## Hard rules the programs follow (as designed; none of it is proven on the clone)

- **Nothing pulses by itself.** In P4 to P8 a pulse train starts only when M10 is written to 1. A cleared (all zero) memory starts nothing.
  The first scan of P4 to P8 resets M10, M12 and the drive latches, so a retained command cannot replay at power-up.
- **P1 lights nothing at D40 = 0.** P1, P2 and P0 have no first-scan reset on purpose: they are also the means to see what survives STOP to
  RUN and a power cycle. A retained M10 or D40 can therefore act at power-up. Only test loads belong on Y40-Y75, so this is harmless on the
  bench by construction, but it is not "safe by default".
- **P9 is the exception on purpose:** it drives a fixed pattern (even last octal digit ON) from a cleared memory, because its job is to show
  what every point does at transitions. Its first scan sets D55 = 1, so the scan overrun is disarmed after every boot.
- No program writes Y0-Y37 except the template pulse programs, and then only the pins a person filled in. P6 also writes Y40-Y47 (burst counter byte).
- Every pulse program has a hard bound (count, frequency, a time cap or window), a manual abort and the RUN/STOP switch.
- No special relay is written. Only M8000, M8002 and M8029 are read, and each is CLONE-DEPENDENT.
