# head-plc: index

Status: PROPOSAL tree for the F3U48-30-16H clone PLC that is DECIDED for the head, NOT FITTED and NOT POWERED.
Every behaviour of the clone (retention, scan, pulse engine, Ethernet protocol) is UNKNOWN. Nothing here has been
run against the board, and no ladder here has been compiled (no GX Works2 exists where it was written). Background and
the gate list: `docs/HEAD-PLC.md`.

Tags used below: CONFIRMED (with a source), INFERRED, GUESS, UNKNOWN, PROPOSAL, CLONE-DEPENDENT, and, since 2026-11-02,
DOC (a manufacturer-supplied document or factory image that the owner states applies to his unit) and CHAT (a one-line
seller answer in a chat). DOC and CHAT are claims on paper. Nothing in this tree is tagged MEASURED, and neither tag passes a gate.

## The maker's documents of 2026-11-02, in one place

On 2026-11-02 the owner supplied a 117-page Chinese F3U-series manual, a factory board diagram, a factory per-channel
register table, factory photos and five lines of seller chat. They are read, logged and tabulated in
`docs/HARDWARE-FINDINGS.md` section 25 (the sources, the one scope note about the model name, the channel table, the
disagreements and the basis chosen, rates, hazards, Ethernet, memory and password, and what stays UNKNOWN). The working view
is `docs/HEAD-PLC.md` section 10. **This tree points to those sections and does not copy their tables.** Logged first in
`docs/SAFETY-RESIDUALS.md` (2026-11-02, later entry). Nothing was measured, connected, powered or sent, and the PLC is still
in its box; the head PLC stays NO-GO for fitting until G0 to G8 pass.

| What the kit now carries from them | Where in this tree | Label |
|---|---|---|
| 16 pulse channels, pulse Yn paired with direction Y(n+0o20), four-pin plugs labelled `DIR+ DIR- PUL- PUL+`, "do not connect 24 V"; per-channel flag and register blocks that are **not monotonic**; the Y10 to Y17 block layout INFERRED | `ladder/axis_pins.json`, `ladder/DEVICES.md` section 8, `INTERFACE.md` section 9.1 | DOC, INFERRED |
| **The ramp registers are times in ms, not pulses/s^2.** ACCEL in the contract stays pulses/s^2. Four options (convert, reject, one fixed ramp, change the contract) are written down and **none is chosen**; the choice waits for the bench | `INTERFACE.md` section 7.1 | DOC |
| **Limit flags are program bits.** The ladder must copy a sensor into the flag, the stop is a deceleration, and that is not a travel limit. ZRN stops from creep without deceleration, PLSV must not change sign while pulsing and BUSY OFF does not mean stopped, `M8029` is one shared flag | `INTERFACE.md` sections 8 and 9.1, `ladder/DEVICES.md` section 8, `ladder/LADDER-README.md` section 11 | DOC |
| **Retention is Flash with no battery** and the write endurance is not stated: rule R7, no cyclic writes to retentive registers until bench T17. **The kit itself conflicts with R7** (the ladder and `HOST_HB` write cyclically; bench programs P0, P2, P3, P6 do too); recorded, not fixed | `INTERFACE.md` section 1 item 5, `ladder/DEVICES.md` section 8 | DOC; conflict recorded |
| Default address `192.168.0.150/24` (inside the ZMC subnet), 8 sockets, sockets 4 to 7 open by default, Modbus TCP only as a socket mode with no port stated, no authentication described. First contact: laptop alone on a direct cable, read-only, connect-only to the open ports; V8.8 facts (192.168.1.88, port 5000) are a different lineage | `tools/PROBE-README.md`, `bench/BENCH-FA.md` card TI | DOC |
| **Never set a keyword** (R6). The factory super-password string is written nowhere in this repository. Network and serial configuration words are changed only by the owner at the bench (R8) | `tools/PROBE-README.md`, `bench/BENCH-FA.md` | DOC, CHAT |
| Rates: CHAT says first 8 axes 300 kHz and last 8 axes 200 kHz; **planning ceiling 200 kHz per axis**; 16 axes together is UNKNOWN. Output state at STOP, power-up and fault: CHAT "same as Mitsubishi" is an expected value to confirm or refute, not a fact; a later UNATTRIBUTED text adds conflicting per-event claims (`docs/HARDWARE-FINDINGS.md` §25.14, `docs/HEAD-PLC.md` §8.3), also to confirm or refute | `bench/BENCH-FA.md` T3, T5, T6, T15 to T17 | CHAT, DOC, UNATTRIBUTED |

Still UNKNOWN after them (`docs/HARDWARE-FINDINGS.md` section 25.11): the physical pin order and level of each pulse header,
the output state at power-up, STOP, error and power loss, the retentive write behaviour, the Y10 to Y17 layout and whether the
instructions accept those outputs, 16-axis rate, whether any input feeds the limit flags, the Modbus TCP port and how it is
enabled, whether a keyword is already set, and what burned the old head board.

## Contract

| Path | One line | State |
|---|---|---|
| `INTERFACE.md` | The register contract between host and PLC: word map in D100 to D399, opcodes, SEQ and block-write rules, gating, error and state codes, timing, host rules H1 to H15, not-provided list, clone-dependent table, and (2026-11-02) the ramp-unit options, the DOC and CHAT pointer table and the A1 to A6 status against the maker's documents. | PROPOSAL. Tables mirror `regmap.json`; edit the JSON first. Layout id 0x0195 unchanged. |
| `regmap.json` | Machine-readable form of the same contract (names, addresses, widths, access, defaults, enums, opcodes, errors, gating matrix, check-word vectors) so a generator or mock can be built from it alone. | PROPOSAL. Layout id 0x0195. |
| `host/regmap_check.py` | Stdlib validator for `regmap.json`: overlaps, range D100 to D399, missing widths, duplicate names and opcodes, check-word vectors, layout id. `--selftest` proves each check can fail. | Runs here. It validates the JSON only, not the board. |

## Host

| Path | One line | State |
|---|---|---|
| `host/plc_link.py` | Host side of the contract: the two-write block form, SEQ and ack handling, check word, heartbeat, stop door, queued writer. Loads its tables from `regmap.json`. Modbus TCP and MC 1E transports are written from reconstructed byte layouts. | PROPOSAL. Tested only against the mock and loopback sockets, never run on a PLC. The 1E layout is UNVERIFIED. |
| `host/mock_plc.py` | Scan-model mock of the PLC built from `regmap.json`, with an in-process channel and a TCP server. | Says nothing about the clone. A mock proves the host code against a model. |
| `host/test_mock_plc.py`, `host/test_plc_link.py` | Tests for the mock and for the link. | Loopback only. Passing means the code matches its author's model. |

## Tools

| Path | One line | State |
|---|---|---|
| `tools/plc_probe.py` | First-contact probe to find which Ethernet protocol the board speaks. Read-only by intention, with an allow-list guard and a refusal list of this machine's own boards. See `tools/PROBE-README.md`. | NOT RUN ON THE TARGET. "Read-only" is an intention on undocumented firmware, not a guarantee. |
| `tools/PROBE-README.md` | How to run the probe on the bench, and what it must never touch. Since 2026-11-02 it carries a first-contact order for the documented default address 192.168.0.150, read-only and connect-only, and says why `discover` is not run against this board yet. | Persian parts for the owner. The tool itself is not changed. |
| `tools/test_plc_probe.py` | Tests for the probe against loopback mocks. | Passing means the tool matches its author's model only. |
| `tools/plc_bench.py` | Bench driver for card T18 step 5 (added 2026-11-02): `status` (read only), `session` (interactive) and `t18` (guided). **It writes to the PLC** (heartbeat, ARM, moves, valves, stop) through `host/plc_link.py`. Refuses this machine's addresses (the list is imported from `plc_probe.py`), needs `--confirm-bench-only`, has no default port, checks every move against the build's window from the pin tables, asks the operator to type STOP_EPOCH before a clear, sends the stop on Ctrl+C, logs each command before the next action. Since 2026-11-02 (review) it refuses every move and the T18 card on axes 4 and 6 (channels Y4 and Y6), whose moves in the best-estimate build write words inside the span rule R8 keeps untouched (`D8410` to `D8419`, `M8438`, `D8438`); it still reads their status and allows SET_COUNT on them. See `docs/HEAD-PLC.md` 11.5. | NOT RUN ON THE TARGET. Not a safety function: its stop reaches only this PLC. |
| `tools/test_plc_bench.py` | Tests for the bench driver against `host/mock_plc.py` with `body="guess_ms"`, in process and on loopback. | Circular about the build: the model and the build have the same author. |

## Ladder

| Path | One line | State |
|---|---|---|
| `ladder/head_v0.il.txt` | Module A (supervisor) as instruction list: ack, heartbeat, watchdog, latched stop, valve policy, ends with `END`. The motion body (module B) goes at a marked insertion point. | Never compiled, never run on a PLC. Hand-maintained. |
| `ladder/head_v0.ladder.txt` | ASCII ladder of the same logic, redrawn from the IL by `check_il_parity.py --draw`. | Same status as the IL. |
| `ladder/DEVICES.md` | Every D, M, T, X, Y device the IL uses. The Z home inputs are placeholders. Section 8 (2026-11-02) maps the maker's channel blocks, the shared devices, the retention classes against the devices the ladder writes every scan, and the DOG inputs. | PROPOSAL. DOC rows are not MEASURED. |
| `ladder/LADDER-README.md` | How to enter the IL into GX Works2, what is and is not verified, per-instruction status, the edits an operator may make. | Every instruction is UNVERIFIED on the clone. |
| `ladder/check_il_parity.py` | Python model of the IL subset, scenario suite, differential run against `host/mock_plc.py`, mutation self-test, ladder redraw. | Runs here. Proves the text against the model, not the clone. |
| `ladder/gen_axis_blocks.py`, `ladder/axis_pins.json` | Generator for module B and its pin table. The table's pul, dir and busy_flag are filled from the maker's factory channel table (DOC, 2026-11-02; axis-to-header assignment a PROPOSAL, Y10 to Y17 busy flags INFERRED). Family, start timeout, DIR polarity and the ramp fields are still null, so the generator refuses it without `--guess` (exit 2). | Motion body is CLONE-DEPENDENT and refused until the bench fills the remaining nulls. Nothing was run on a PLC. |
| `ladder/test_gen_axis_blocks.py` | Tests for the generator and for module B spliced into module A, against a Python pulse-engine stand-in. | The stand-in is invented; it proves nothing about the clone. |
| `ladder/axis_pins.guess.json`, `ladder/head_v0.guess.il.txt`, `ladder/head_v0.guess.ladder.txt` | **Best-estimate bench build (2026-11-02, later still).** On the owner's instruction every null of `axis_pins.json` is filled with its closest estimate in a separate file (each with a label, a reason and the bench test that replaces it), and `gen_axis_blocks.py --guess` builds the whole program from it: module A plus module B for 16 axes on the millisecond ramp path (`INTERFACE.md` section 7.2), about 11,700 steps. Since 2026-11-02 (review) module B refuses a move on a channel still busy from an earlier train (reason 4), and the drawing carries the IL's BEST-ESTIMATE banner. | Nothing MEASURED. BENCH ONLY (`bench/BENCH-FA.md` card T18); ARM is possible with it; fitting stays NO-GO until G0 to G8 pass. `axis_pins.json` and `head_v0.il.txt` are unchanged. Not compiled, not run on a PLC. |

## Bench

| Path | One line | State |
|---|---|---|
| `bench/BENCH-FA.md` | The Persian bench cards for the owner: Parts A to C, card TI and tests T0 to T17. T15 (channel blocks Y10 to Y17), T16 (instruction acceptance, direction pairing, limit flags) and T17 (write-once retention) were added 2026-11-02, and T0 to T14 were updated with the DOC and CHAT expected values. | Nothing has been run. Every expected value is DOC or CHAT, never MEASURED. |
| `bench/RESULTS-FA.md` | The empty results sheet that goes with the cards. | Empty on purpose. |
| `bench/programs/INDEX.md` | English reference for what each bench program is, what it touches and how it can fail. | The offline model and test scripts for the programs are not in the repository. |
| `bench/programs/P0_smoke.il.txt` to `P9_boot_to_safe.il.txt` | Ten bench programs. P0 to P3 and P9 are executable, P4 to P8 are templates with no executable line. | NOT COMPILED, NOT RUN. UNVERIFIED ON THE CLONE. |

## Running the checks

```
python3 -I head-plc/host/regmap_check.py             # validate regmap.json
python3 -I head-plc/host/regmap_check.py --selftest  # mutate a copy and confirm every check fires
python3 -I head-plc/host/regmap_check.py --print-layout-id
python3 -I -m unittest discover -s head-plc/host -p 'test_*.py'
python3 -I -m unittest discover -s head-plc/tools -p 'test_*.py'
python3 -I -m unittest discover -s head-plc/ladder -p 'test_*.py'
python3 -I head-plc/ladder/check_il_parity.py            # static checks, scenarios, differential run
python3 -I head-plc/ladder/check_il_parity.py --selftest # mutations of the IL text, each must be caught
```

Under `python3 -I` the script directory is not on `sys.path`, so another script cannot `import regmap_check`.
Load it by path with `importlib.util.spec_from_file_location` and pass it the path to `regmap.json`.
Run the commands from the repository root. A pass proves only that the text matches its model.

## What is blocked

- **Fit to the head: NO-GO** until gates G0 to G8 in `docs/HEAD-PLC.md` pass. This tree does not change that.
- **Transport binding** (Modbus TCP versus MC protocol versus something else): UNKNOWN until the bench shows it. The documents give an address and a socket model but no Modbus TCP port and no way to enable it without the owner writing an option word (R8). **`plc_probe.py discover` and `udp-discover` are not run against this board** (`docs/HEAD-PLC.md` 10.3 item 4) until a later code stage makes the documented programming-port sockets connect-only.
- **`HOME` opcode:** RESERVED. It is refused until the clone's homing and limit-input behaviour is known (G8). The documents add hazards, not an answer: ZRN stops from creep without deceleration, only four DOG inputs are fast, and the limit flags are program bits.
- **Ladder motion body:** CLONE-DEPENDENT. The pulse instruction family, its start timeout, the DIR polarity, its maximum rate with 16 axes and its count readback are UNKNOWN. The ramp registers are ms times and the conversion from pulses/s^2 is an undecided choice (`INTERFACE.md` section 7.1), so `gen_axis_blocks.py` keeps refusing the canonical table. The best-estimate bench build above is the one exception, and it is not a choice for the head.
- **`CAP_*` words:** stay 0 in `ladder/head_v0.il.txt` until bench tests T5 to T7. While any is 0, `ARM` is refused, so no speed or acceleration ceiling is invented there. The best-estimate bench build carries guessed, non-zero pulse-engine ceilings so that ARM can be exercised on the bench; they are not measurements and never go to the head.
- **Retention:** the documents say Flash, no battery, `D200` to `D7999` and `R0` to `R32767` retentive, `D0` to `D199` and `M0` to `M499` ambiguous, and give no write timing or endurance (DOC). Which range survives a power cycle is UNKNOWN until bench T17, and rule R7 (no cyclic writes to retentive registers) is violated by the kit as it stands. The contract boots to STOP_LATCHED regardless.
  That is a state of the ladder, not a safe state: the pin states at power-up are UNKNOWN until bench test T3 (the chat line "same as Mitsubishi" names no state).
- **Valve policy on stop (hold or drop):** PENDING OWNER DECISION. The default in the contract is hold, and hold only holds while the
  ladder scans: after a PLC restart the pins do what the clone hardware does.
- **Atomic block writes:** UNKNOWN. Until proven, hosts must use the two-write form in `INTERFACE.md` section 4.2.
- **Host integration** into `webui-server.ps1` and `cycle.ps1`: not started, and not to start before bench results.

## Residuals

The contract is not a safety function, and nothing in this tree is one. It adds no E-stop, no second channel, no guard
interlock and no monitoring of the head's power path. The standing residuals in `docs/SAFETY-RESIDUALS.md` (latest entry
2026-11-02) are unchanged: single-channel safety wiring, no external device monitoring, no guard interlock, no travel limit
enforced by any controller or drive (the Z limit words are a host-side duplicate and the PLC's limit flags are program
bits), and an E-stop that needs a person, so that nothing stops the machine automatically except software that may itself
have failed. `UnverifiedRotationFeedback` is active (the R motors were swapped), Y1/Y2 racking is undetected, the vendor
boards acknowledge nothing (for the head leg, only after a bench proof), and Z height is a belief because Z is open loop. The
head leg of every software stop reaches no device today; the E-stop's effect on the head's driver supply, valve supply, pump
and a held part is unrecorded, and so is whether a Z carriage holds or falls when its driver loses power. The hold-or-drop
decision and the stop and E-stop arrangement for the head are open owner decisions. A stop must reach three independent
controllers over three independent links, and the arm gate and admission check are per command, not per link; nothing here
models a stop accepted by only some of them. The PLC is an uncertified device with opaque firmware, unknown retention and
unauthenticated Ethernet (two TCP sockets and two UDP sockets open by default, DOC). The documents and chat lines of
2026-11-02 pass no gate.
