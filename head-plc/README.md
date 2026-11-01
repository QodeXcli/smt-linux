# head-plc: index

Status: PROPOSAL tree for the F3U48-30-16H clone PLC that is DECIDED for the head, NOT FITTED and NOT POWERED.
Every behaviour of the clone (retention, scan, pulse engine, Ethernet protocol) is UNKNOWN. Nothing here has been
run against the board, and no ladder here has been compiled (no GX Works2 exists where it was written). Background and
the gate list: `docs/HEAD-PLC.md`.

Tags used below: CONFIRMED (with a source), INFERRED, GUESS, UNKNOWN, PROPOSAL, CLONE-DEPENDENT.

## Contract

| Path | One line | State |
|---|---|---|
| `INTERFACE.md` | The register contract between host and PLC: word map in D100 to D399, opcodes, SEQ and block-write rules, gating, error and state codes, timing, host rules H1 to H15, not-provided list, clone-dependent table. | PROPOSAL. Tables mirror `regmap.json`; edit the JSON first. |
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
| `tools/PROBE-README.md` | How to run the probe on the bench, and what it must never touch. | Persian parts for the owner. |
| `tools/test_plc_probe.py` | Tests for the probe against loopback mocks. | Passing means the tool matches its author's model only. |

## Ladder

| Path | One line | State |
|---|---|---|
| `ladder/head_v0.il.txt` | Module A (supervisor) as instruction list: ack, heartbeat, watchdog, latched stop, valve policy, ends with `END`. The motion body (module B) goes at a marked insertion point. | Never compiled, never run on a PLC. Hand-maintained. |
| `ladder/head_v0.ladder.txt` | ASCII ladder of the same logic, redrawn from the IL by `check_il_parity.py --draw`. | Same status as the IL. |
| `ladder/DEVICES.md` | Every D, M, T, X, Y device the IL uses. The Z home inputs are placeholders. | PROPOSAL. |
| `ladder/LADDER-README.md` | How to enter the IL into GX Works2, what is and is not verified, per-instruction status, the edits an operator may make. | Every instruction is UNVERIFIED on the clone. |
| `ladder/check_il_parity.py` | Python model of the IL subset, scenario suite, differential run against `host/mock_plc.py`, mutation self-test, ladder redraw. | Runs here. Proves the text against the model, not the clone. |
| `ladder/gen_axis_blocks.py`, `ladder/axis_pins.json` | Generator for module B and its pin table. The table is ALL NULL, so the generator refuses (exit 2). | Motion body is CLONE-DEPENDENT and refused until the table is filled from the seller's manual or the bench. |
| `ladder/test_gen_axis_blocks.py` | Tests for the generator and for module B spliced into module A, against a Python pulse-engine stand-in. | The stand-in is invented; it proves nothing about the clone. |

## Bench

| Path | One line | State |
|---|---|---|
| `bench/BENCH-FA.md` | The Persian bench cards for the owner: Parts A to C and tests T0 to T14. | Nothing has been run. |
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
- **Transport binding** (Modbus TCP versus MC protocol versus something else): UNKNOWN until the probe has been run on the bench.
- **`HOME` opcode:** RESERVED. It is refused until the clone's homing and limit-input behaviour is known (G8).
- **Ladder motion body:** CLONE-DEPENDENT. The pulse instruction, its maximum rate and its count readback are UNKNOWN.
- **`CAP_*` words:** stay 0 until bench tests T5 to T7. While any is 0, `ARM` is refused, so no speed or acceleration ceiling is invented.
- **Retention:** whether any D word survives power-off, and which range, is UNKNOWN. The contract boots to STOP_LATCHED regardless.
  That is a state of the ladder, not a safe state: the pin states at power-up are UNKNOWN until bench test T3.
- **Valve policy on stop (hold or drop):** PENDING OWNER DECISION. The default in the contract is hold, and hold only holds while the
  ladder scans: after a PLC restart the pins do what the clone hardware does.
- **Atomic block writes:** UNKNOWN. Until proven, hosts must use the two-write form in `INTERFACE.md` section 4.2.
- **Host integration** into `webui-server.ps1` and `cycle.ps1`: not started, and not to start before bench results.

## Residuals

The contract is not a safety function. It adds no E-stop, no second channel, no guard interlock and no monitoring of
the head's power path. The standing residuals in `docs/SAFETY-RESIDUALS.md` are unchanged: single-channel safety wiring,
no external device monitoring, no guard interlock, no controller-side travel limit (the Z limit words are a host-side
duplicate), and an E-stop that needs a person. `UnverifiedRotationFeedback` is active (the R motors were swapped), Y1/Y2
racking is undetected, the vendor boards acknowledge nothing, and Z height is a belief. A stop must reach three
independent controllers over three independent links; nothing here models a stop accepted by only some of them.
