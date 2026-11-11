# Head PLC register contract (HRI v1)

**PROPOSAL. Never compiled, never run on any PLC. DECIDED 2026-11-01, NOT FITTED, NOT POWERED. Nothing in this file moves or powers anything.**

This is the stable seam between the host (`webui-server.ps1` and `cycle.ps1`, in a later stage) and the head PLC (the F3U48 clone). The ladder body that makes pulses is the replaceable part. This contract is not.

- **Machine-readable twin: `regmap.json`.** It is authoritative for every address and number. The tables in this file are generated from it; if the two differ, `regmap.json` wins. `host/regmap_check.py` validates it: overlaps, range D100-D399, widths, duplicate opcodes and codes, unassigned words, layout id, check-word vectors.
- **Context.** `docs/HEAD-PLC.md` (why a mailbox, section 4.4; gates G0 to G8, section 1) and `docs/SAFETY-RESIDUALS.md` (2026-11-01).
- **Tags.** CONFIRMED (a source is named), INFERRED (reasoned, must be checked), GUESS (no evidence either way), UNKNOWN (nobody has the fact), PROPOSAL (a design choice of this contract, not a fact about the hardware), CLONE-DEPENDENT (the clone's behaviour decides), ASSUMPTION (the contract needs it and the bench must prove it). Added 2026-11-02: **DOC** (a manufacturer-supplied document or factory image that the owner states applies to his unit; one scope note, recorded once in `docs/HARDWARE-FINDINGS.md` section 25.1: the silk reads F3U48-30-16H-4AD-2DA-2T-USB-Ethernet and the factory diagram is for the sibling F3U48-32-16H-CANOPEN) and **CHAT** (a one-line answer from the seller shop in a chat). DOC and CHAT are claims on paper. Nothing is tagged MEASURED, and no DOC or CHAT row proves an assumption of section 10 or passes a gate.
- **What was run.** Nothing on a PLC: no GX Works2 and no PowerShell exist in the authoring environment and nothing was sent to hardware. The validator runs on `regmap.json`. Anything that models this contract (a mock) says nothing about the real board.

## 1. Conventions

1. **D numbers.** Addresses are D register numbers, D100 to D399 only. Never D8000 or above (special registers). The contract is protocol-neutral: the transport maps D number n to a Modbus holding register or to an MC device. That mapping, the offset and the function codes are UNKNOWN until the seller proves the protocol (`docs/HEAD-PLC.md` section 4.1).
2. **Words.** A word is 16 bits. Signed values are two's complement.
3. **32-bit values** are two consecutive words, **low word first** (Mitsubishi DMOV convention): D(n) holds bits 0 to 15, D(n+1) holds bits 16 to 31. Same on every transport; a Modbus client must not reorder them.
4. **One writer per word.** The "Written by" column is binding. Two deliberate exceptions: (a) on the first scan the ladder writes defaults into the host-owned words; (b) `STOP_REQ` (D141) is written by any host connection and consumed by the ladder.
5. **Retention: which ranges keep their value is UNKNOWN on this unit** (the coin-cell footprint is empty). The contract is safe whatever is retained: the ladder initialises every contract word on the first scan, except `BOOT_COUNT_LATCHED` (D200), which is the only word read before it is initialised. The latched range D200-D511 is a PRECEDENT from another clone family's manual (Amsamotion FX3U-M32M, as extracted by a summarising fetch tool, not re-read), not this board's. If bench T2 shows another range, move that one word.
   - **What the maker's documents say (DOC, 2026-11-02; detail in `docs/HARDWARE-FINDINGS.md` section 25.10).** Program and data memory is Flash with no battery. The factory text lists `D200` to `D7999` as power-off memory, software-settable, and the manual's device tables list `D200` to `D7999`, `D8000` to `D8511` and `R0` to `R32767` as retentive; `D0` to `D199` and `M0` to `M499` are marked "supports retention", which is ambiguous (kept, or configurable). **When a value is written to Flash, how a power loss during that write is handled, and the write endurance are not stated.** So D200 (`BOOT_COUNT_LATCHED`), the config area D144-D158 and the whole D100-D399 contract range may all be in a retentive class on this unit. That does not break the first-scan initialisation above. It does matter for writes: **rule R7 (`docs/HEAD-PLC.md` 6.1): no retentive register is written cyclically until the bench shows which ranges are retentive and how they are written.**
   - **Open conflict with R7, recorded and not fixed here.** Three groups of words are written cyclically as the kit stands. (a) The ladder publishes `D100` to `D123` and `D128` to `D135` every scan (`PLC_HB` changes every scan), and the link worker writes `HOST_HB` (`D140`) every 100 ms: these sit in `D0` to `D199`, the ambiguous class. (b) The ladder also publishes `D306` to `D369` every scan and keeps private masters and samples in `D400` to `D999` that it rewrites every scan (`ladder/DEVICES.md` sections 2 and 4): these sit in `D200` to `D7999`, which the DOC calls retentive. (c) The bench programs P0, P2, P3 and P6 count or copy into D cells every scan (`bench/programs/INDEX.md`). Whether a write that changes nothing still wears the Flash, and whether a retentive cell is written to Flash at once or at power loss, are not stated. Which words may be written cyclically is decided by bench T17, which names the volatile ranges. No word, address or layout id changes before then; `regmap.json` is untouched and `head_v0` is not edited. Until T17, no soak (T10) and no long run of `head_v0` or of these programs starts on a real board.
6. **Units.** Counts in pulses, speed in pulses/s, acceleration in pulses/s^2, time in ms. The PLC knows no millimetres and no degrees. **The factory's own ramp registers are times in milliseconds, not pulses/s^2** (DOC, `docs/HARDWARE-FINDINGS.md` sections 25.3 and 25.4): see section 7.1 for what that does to the ACCEL unit. The documented 32-bit frequency operand of ZRN, DRVI, DRVA and DVIT runs from 10 to 200,000 Hz (DOC, manual pp.43, 51, 55); PLSV takes -999,999 to +999,999 Hz in its 32-bit form (DOC, p.58; its maximum-speed register starts at 200,000 Hz, p.60); the operands of PLSY and PLSR are not described. **PROPOSAL (not in the host contract, not in `regmap.json`, not tested, and carried by no contract code):** a body built on DRVI answers RANGE for a SPEED below 10 pulses/s, because 10 Hz is the documented floor of that instruction even though the contract accepts 1 as a number. The floor applies only to the instructions the generator actually emits; DPLSY has no documented floor, so this line gives it none.
7. **Axes.** Index 0 to 7 = Z1 to Z8, 8 to 15 = R1 to R8. Axis mask bit a = axis a. Which physical header carries which axis is a wiring fact in the ladder I/O table, not here.
8. **Sign.** Z counts: 0 is the operator zero at the top, negative is down, positive is up. This is the vendor wire convention carried over (`z_down_sign = -1`, `webui-server.ps1:2994`, observed 2026-10-16). INFERRED to hold behind the PLC: DIR polarity and homing direction are re-proven at gate G8. R has no sign convention in the contract.

## 2. Word map (generated from `regmap.json`)

| Words | Block | Writer |
|---|---|---|
| D100-D123 | PLC status, polled every period (one read of D100 to D123) | PLC |
| D128-D135 | PLC ceilings, read once at connect | PLC |
| D140-D141 | Host session words | host |
| D144-D158 | Config area, latched at ARM (a write while armed changes nothing until the next ARM) | host |
| D160-D167 | Command mailbox, SEQ last | host |
| D200 | Latched class | PLC |
| D210-D305 | Per-axis staged command parameters (host-written) | host |
| D306-D369 | Per-axis status (PLC-written) | PLC |
| (gaps) | reserved: ladder writes 0, no meaning in v1 | nobody |

Defaults are what the first scan's init writes. The publish stage of the same scan then sets RUN_ALIVE and adds 1 to PLC_HB, so the first host read sees STATE 0x0003 and PLC_HB 1.

| D | Words | Name | Type | Written by | Default | Meaning |
|---|---|---|---|---|---|---|
| D100 | 1 | `PLC_HB` | u16 | ladder | 0 | Heartbeat. +1 (mod 65536) every scan, written last in the scan. The same value in two polls 100 ms apart means the PLC is not scanning or the image is stale. |
| D101 | 1 | `IF_MAGIC` | u16 | ladder | 0x4850 | Constant 0x4850 ('HP'). Anything else: the host is not talking to this contract. |
| D102 | 1 | `IF_VERSION` | u16 | ladder | 1 | Constant 1. Bumped on any change that is not backward compatible. |
| D103 | 1 | `LAYOUT_ID` | u16 | ladder | 0x0195 | Constant. CRC-16/CCITT-FALSE of the layout, equal to contract.layout_id. The host refuses to ARM on a mismatch with its own regmap.json. |
| D104 | 1 | `STATE` | bits | ladder | 0x0002 | State bits (bitfield state). Init writes STOP_LATCHED; the publish of the same scan adds RUN_ALIVE, so the first host read sees 0x0003. |
| D105 | 1 | `STOP_CAUSE` | enum | ladder | 1 | Why the stop is latched; the first cause is kept until CLEAR_FAULT. 0 only while no stop is latched. After the first scan: BOOT. |
| D106 | 1 | `FAULT_CODE` | enum | ladder | 0 | Latched fault detail, first kept until CLEAR_FAULT. 0 = none. |
| D107 | 1 | `ACK_SEQ` | u16 | ladder | 0 | Last mailbox SEQ consumed in order, accepted or rejected. Written last of the result group. 0 after boot. |
| D108 | 1 | `ACK_STATUS` | enum | ladder | 0 | Result of the command ACK_SEQ names: 0 none, 1 accepted, 2 rejected. |
| D109 | 1 | `LAST_ERROR` | u16 | ladder | 0 | Reason for the last rejection (errors table). 0 when the last consumed command was accepted. Written only together with ACK_SEQ, when a command is consumed. |
| D110 | 1 | `ERROR_AXIS` | u16 | ladder | 65535 | Axis index 0-15 that caused the last rejection, 0xFFFF when the reason is not axis-specific or the command was accepted. Written with LAST_ERROR. |
| D111 | 1 | `DONE_SEQ` | u16 | ladder | 0 | Highest SEQ such that that command and every earlier consumed command have finished (a rejected command finishes at once). Finished is not arrived: see the axis flags. |
| D112 | 1 | `REJECT_SEQ` | u16 | ladder | 0 | Last SEQ that was not consumed because it was neither ACK_SEQ nor ACK_SEQ+1 (the SEQ_GAP condition). Never advances ACK_SEQ and never touches LAST_ERROR. |
| D113 | 1 | `STOP_EPOCH` | u16 | ladder | 1 | Counts stop events (every consumed STOP_REQ, every accepted STOP_ALL, every watchdog trip, every fault latch). The first scan sets 1. CLEAR_FAULT must echo the value the host last read. |
| D114 | 1 | `STOP_REQ_COUNT` | u16 | ladder | 0 | Number of STOP_REQ values consumed since boot (mod 65536). Lets the stop door confirm its own write was seen. |
| D115 | 1 | `BOOT_COUNT` | u16 | ladder | 0 | Copy of BOOT_COUNT_LATCHED, refreshed every scan so one poll block holds it. Retention UNKNOWN: the value may be 1 after every boot, so it is never the only restart signal. |
| D116 | 1 | `HOST_HB_AGE_MS` | u16 | ladder | 0 | Milliseconds since HOST_HB last changed, saturating at 65535. Resolution no coarser than 10 ms (CLONE-DEPENDENT timer). |
| D117 | 1 | `ACTIVE_WDOG_MS` | u16 | ladder | 500 | Host-watchdog window in force: the default until the first ARM, afterwards the value ARM latched. |
| D118 | 1 | `ACTIVE_VALVE_POLICY` | enum | ladder | 0 | Valve policy in force on a stop: default until the first ARM, afterwards the value ARM latched. PENDING OWNER DECISION (see CFG_VALVE_POLICY). |
| D119 | 1 | `AXIS_BUSY_MASK` | bits | ladder | 0x0000 | Bit a = axis a is issuing pulses. Mirrors the BUSY bit of AX_STATUS[a].STATE. |
| D120 | 1 | `AXIS_FAULT_MASK` | bits | ladder | 0x0000 | Bit a = axis a has a latched fault. Mirrors the FAULT bit of AX_STATUS[a].STATE. |
| D121 | 1 | `VALVE_CMD` | bits | ladder | 0x0000 | Bit n = vacuum valve of nozzle n+1 commanded ON by the last accepted VALVE_SET. Bits 8-15 always 0. Cleared by a stop under the drop policy. First scan: see section 5.3. |
| D122 | 1 | `VALVE_STATE` | bits | ladder | 0x0000 | Ladder read-back of the 8 valve output points. An output image: not coil voltage, not coil current, not vacuum, not air state. Bit n = nozzle n+1. |
| D123 | 1 | `Z_HOME_RAW` | bits | ladder | 0x0000 | Raw input image of the 8 Z home inputs. Bit n = Z(n+1), 1 = the input point is ON. Sensor type and polarity UNKNOWN, so 1 does not mean 'at home'. Which X point feeds which bit is in the ladder I/O table. |
| D124-D127 | 4 | `RSV_PLC_124` | reserved | none | 0 | Reserved. |
| D128 | 2 | `CAP_Z_MAX_SPEED` | u32 | ladder | 0 | Ladder ceiling, pulses/s, compiled in after bench T5 to T7. 0 = not measured: ARM is refused (CONFIG_INVALID) while any CAP is 0. |
| D130 | 2 | `CAP_Z_MAX_ACCEL` | u32 | ladder | 0 | Ladder ceiling, pulses/s^2, in the host-facing unit. 0 = not measured. |
| D132 | 2 | `CAP_R_MAX_SPEED` | u32 | ladder | 0 | Ladder ceiling, pulses/s. 0 = not measured. |
| D134 | 2 | `CAP_R_MAX_ACCEL` | u32 | ladder | 0 | Ladder ceiling, pulses/s^2. 0 = not measured. |
| D136-D139 | 4 | `RSV_PLC_136` | reserved | none | 0 | Reserved. |
| D140 | 1 | `HOST_HB` | u16 | link worker | 0 | Host heartbeat. The link worker adds 1 (mod 65536) every period. Any change counts as alive; rewriting the same value counts as silence. |
| D141 | 1 | `STOP_REQ` | u16 | any host connection | 0 | Dedicated stop (STOP_ALL as one word, no mailbox, no SEQ). Any host connection writes a nonzero value (contract value 1) with one single-register write. Nobody writes 0. The ladder consumes it by subtracting the value it read, so a write that lands during the scan is not lost. |
| D142-D143 | 2 | `RSV_HOST_142` | reserved | none | 0 | Reserved. |
| D144 | 1 | `CFG_VALVE_POLICY` | enum | request thread | 0 | What a stop does to the vacuum valves: 0 hold (leave as they are), 1 drop (all OFF). Default 0 because the repo's stop leaves a held part held (webui-server.ps1:8444-8445). PENDING OWNER DECISION. Latched at ARM. |
| D145 | 1 | `CFG_WDOG_MS` | u16 | request thread | 500 | Requested host-watchdog window in ms, 200 to 5000 (GUESS). Latched at ARM. |
| D146 | 2 | `CFG_Z_LIMIT_LO` | i32 | request thread | -4200 | Z soft limit, deepest allowed commanded count, pulses. Default -4200 = 42.0 mm x 100 pulses/mm with down negative (webui-server.ps1:2992-2994). HOST-SIDE DUPLICATE, not a controller-enforced limit. Latched at ARM. |
| D148 | 2 | `CFG_Z_LIMIT_HI` | i32 | request thread | 0 | Z soft limit, highest allowed commanded count (the top), pulses. Default 0. Same status as CFG_Z_LIMIT_LO. |
| D150 | 2 | `CFG_Z_MAX_SPEED` | u32 | request thread | 0 | Requested Z speed ceiling, pulses/s. 0 = unset: ARM refused. Must be <= CAP_Z_MAX_SPEED. Latched at ARM. |
| D152 | 2 | `CFG_Z_MAX_ACCEL` | u32 | request thread | 0 | Requested Z accel ceiling, pulses/s^2. 0 = unset. Must be <= CAP_Z_MAX_ACCEL. |
| D154 | 2 | `CFG_R_MAX_SPEED` | u32 | request thread | 0 | Requested R speed ceiling, pulses/s. 0 = unset. Must be <= CAP_R_MAX_SPEED. |
| D156 | 2 | `CFG_R_MAX_ACCEL` | u32 | request thread | 0 | Requested R accel ceiling, pulses/s^2. 0 = unset. Must be <= CAP_R_MAX_ACCEL. |
| D158 | 1 | `CFG_CHECK` | u16 | request thread | 0 | Check word over D144 to D157 in address order (check_word algorithm). Verified at ARM only. |
| D159 | 1 | `RSV_HOST_159` | reserved | none | 0 | Reserved. |
| D160 | 1 | `MB_OPCODE` | u16 | request thread | 0 | Opcode (opcodes table). 0 = NOP, so a zeroed mailbox is a NOP. |
| D161 | 1 | `MB_AXIS_MASK` | bits | request thread | 0x0000 | Bit a = axis a takes part (MOVE_ABS, MOVE_REL, SET_COUNT). Other opcodes ignore it. |
| D162 | 1 | `MB_ARG0` | u16 | request thread | 0 | Argument 0: CLEAR_FAULT = the STOP_EPOCH the host read; VALVE_SET = valve mask. |
| D163 | 1 | `MB_ARG1` | u16 | request thread | 0 | Argument 1: VALVE_SET = valve value bits. |
| D164 | 1 | `MB_ARG2` | u16 | request thread | 0 | Reserved argument, ignored in v1, covered by the check word. |
| D165 | 1 | `MB_ARG3` | u16 | request thread | 0 | Reserved argument, ignored in v1, covered by the check word. |
| D166 | 1 | `MB_CHECK` | u16 | request thread | 0 | Check word over [SEQ, OPCODE, AXIS_MASK, ARG0..ARG3, AX_CMD words of the masked axes] (check_word section). |
| D167 | 1 | `MB_SEQ` | u16 | request thread | 0 | Sequence number. The LAST word of the mailbox and the commit: the ladder looks at nothing else until this changes. |
| D168-D199 | 32 | `RSV_168` | reserved | none | 0 | Reserved. |
| D200 | 1 | `BOOT_COUNT_LATCHED` | u16 | ladder | not initialised | Boot counter master: +1 on the first scan. The ONLY word the ladder reads before initialising. Retention UNKNOWN (empty battery footprint); D200-D511 is the latched range of another clone family (PRECEDENT), not of this board. If it does not retain, it reads 1 after every boot. |
| D201-D209 | 9 | `RSV_201` | reserved | none | 0 | Reserved. |
| D210+6a, D211+6a | 2 | `AX_CMD[a].TARGET` | i32 | request thread | 0 | MOVE_ABS: target commanded count, pulses. MOVE_REL: signed delta, pulses. SET_COUNT: the new commanded count. |
| D212+6a, D213+6a | 2 | `AX_CMD[a].SPEED` | u32 | request thread | 0 | Pulses/s. 1 to the class ceiling, else RANGE. Never clamped. |
| D214+6a, D215+6a | 2 | `AX_CMD[a].ACCEL` | u32 | request thread | 0 | Pulses/s^2, the host-facing unit. 1 to the class ceiling, else RANGE. The ladder converts to the clone's ramp unit (CLONE-DEPENDENT) and rejects what it cannot realise. |
| D306+4a | 1 | `AX_STATUS[a].STATE` | bits | ladder | 0x0000 | Axis state bits. After the first scan 0 (no valid count). |
| D307+4a | 1 | `AX_STATUS[a].ERR` | enum | ladder | 0 | Latched axis fault, 0 = none. Cleared by CLEAR_FAULT. |
| D308+4a, D309+4a | 2 | `AX_STATUS[a].COUNT` | i32 | ladder | 0 | COMMANDED COUNT, NOT MEASURED POSITION. The ladder's tally of pulses issued since the last SET_COUNT. Open loop: lost steps are invisible. Meaningful only while COUNT_VALID is set. |
| D370-D399 | 30 | `RSV_370` | reserved | none | 0 | Reserved. |

AX_CMD[a] is D(210 + 6a) to D(215 + 6a); AX_STATUS[a] is D(306 + 4a) to D(309 + 4a), for a = 0 to 15 (Z1 to Z8, then R1 to R8). In AX_CMD, Z1 to Z8 are D210-D257 and R1 to R8 are D258-D305. In AX_STATUS, Z1 to Z8 are D306-D337 and R1 to R8 are D338-D369.

**Note on `AX_CMD[a].ACCEL` (added 2026-11-02; the table above is generated from `regmap.json` and is not edited).** The word stays pulses/s^2 at the contract. The maker's ramp registers are times in milliseconds (DOC), so the ladder needs a conversion or a refusal; the four options, none chosen, are in section 7.1.

### 2.1 Read and write groups

Request sizes stay within the MC 1E cap of 32 words per command (PRECEDENT: the Mitsubishi FX3U-ENET manual as extracted by a summarising fetch tool, not re-read; Modbus allows 125 registers per read). One request never splits one axis's six AX_CMD words.

| Read group | Words | Use |
|---|---|---|
| STATUS: D100-D123 | 24 | Every poll. Everything the host needs to see. |
| CAPS: D128-D135 | 8 | Once at connect. |
| HOST_READBACK: D140-D167 | 28 | Adopt and debug: the host's own words as the PLC holds them. |
| AXSTAT_Z: D306-D337 | 32 | Z1-Z8 status, STATE ERR COUNT x8. |
| AXSTAT_R: D338-D369 | 32 | R1-R8 status. |

| Write group | Words | Use |
|---|---|---|
| HB: D140 | 1 | Single-register write by the link worker. |
| STOP: D141 | 1 | Single-register write by the door or the main thread. |
| CFG: D144-D158 | 15 | Config words and CFG_CHECK in one request. Takes effect at the next ARM; a write while armed changes nothing until then. |
| MAILBOX_PAYLOAD: D160-D166 | 7 | OPCODE..CHECK in one request (step 2 of the two-write form). |
| MAILBOX_SEQ: D167 | 1 | SEQ alone, after the payload response (step 4). |
| AX_CMD_Z1_Z5: D210-D239 | 30 | Example: five axes in one request. Never split one axis across two requests. |

**No snapshot of the whole image.** The contract image, D100 to D399, is 300 words. It cannot be read in one frame on any stack with a 125-word cap (Modbus allows 125 registers per read, Modbus Application Protocol V1.1b3 section 6.3; MC 1E allows 32), so there is no single snapshot of it. The coherence unit is the read group above, one frame each. A host never treats two groups as read in the same scan, and never combines a value from one group with a value from another as if they were taken together. The check word and the SEQ-last rule already assume this; the note makes it explicit so that nobody later adds a "read the whole map" call and trusts it. Whether even one group is a scan-consistent snapshot is UNKNOWN (section 9, "Scan time and request servicing").

## 3. Bits and codes (stable numbers)

### STATE bits (D104)

| Bit | Name | Meaning |
|---|---|---|
| 0 | RUN_ALIVE | Set by the ladder every scan. 1 beside a frozen PLC_HB means a stale image. |
| 1 | STOP_LATCHED | A stop is latched. Cleared only by CLEAR_FAULT. |
| 2 | ARMED | Motion and valve-ON commands may be accepted. |
| 3 | WDOG_TRIPPED | The host heartbeat was silent longer than the window. Cleared only by CLEAR_FAULT. |
| 4 | FAULT | A latched fault (FAULT_CODE nonzero). Cleared only by CLEAR_FAULT. |

Bits not listed are reserved and read 0.

### AX_STATUS[a].STATE bits

| Bit | Name | Meaning |
|---|---|---|
| 0 | BUSY | Pulses are being issued. |
| 1 | DONE | The last accepted move issued all its pulses. Cleared when the next move is accepted. Not proof the nozzle arrived. |
| 2 | ABORTED | A move was cut short (stop, DISARM, watchdog, fault). COMMANDED COUNT may be short of the target. Cleared by the next accepted move or SET_COUNT. |
| 3 | COUNT_VALID | The commanded count refers to an operator-declared zero. 0 after boot and after an abort. Set only by SET_COUNT. |
| 4 | FAULT | ERR is nonzero. Cleared only by CLEAR_FAULT. |

Bits not listed are reserved and read 0.

### ACK_STATUS

| Code | Name | Meaning |
|---|---|---|
| 0 | NONE | No command consumed since boot. |
| 1 | ACCEPTED | The command ACK_SEQ names was accepted and started or done. |
| 2 | REJECTED | Consumed and refused; LAST_ERROR says why; nothing happened. |

### STOP_CAUSE

| Code | Name | Meaning |
|---|---|---|
| 0 | NONE | No stop latched. |
| 1 | BOOT | First scan after power-up or STOP-to-RUN. |
| 2 | STOP_REQ | The dedicated STOP_REQ word. |
| 3 | STOP_CMD | The STOP_ALL opcode. |
| 4 | WATCHDOG | Host heartbeat silent longer than the window. |
| 5 | FAULT | An axis or ladder fault; FAULT_CODE says which. |

### FAULT_CODE and AX_STATUS[a].ERR

| Code | Name | Meaning |
|---|---|---|
| 0 | NONE | No fault. |
| 1 | PULSE_ENGINE | The clone reported a pulse-instruction error. CLONE-DEPENDENT detection. |
| 2 | COUNT_MISMATCH | Expected and read-back pulse count disagree after a move. CLONE-DEPENDENT detection. |
| 3 | INTERNAL | A ladder self-check failed (a state invariant of this contract is violated). |

### valve policy (CFG_VALVE_POLICY, ACTIVE_VALVE_POLICY)

| Code | Name | Meaning |
|---|---|---|
| 0 | HOLD | A stop leaves the vacuum valves as they are. This means the ladder stops writing them; it holds only while the ladder scans. In CPU STOP, after a fault or a watchdog reset the pins do whatever the clone hardware does (UNKNOWN, gate G3). |
| 1 | DROP | A stop switches all 8 vacuum valves OFF. |

### LAST_ERROR codes

| Code | Name | Meaning |
|---|---|---|
| 0 | OK | Accepted. |
| 1 | SEQ_GAP | Name of the condition: SEQ is neither ACK_SEQ nor ACK_SEQ+1. Not consumed. Signalled only by REJECT_SEQ; never written to LAST_ERROR. |
| 2 | CHECK | Check word mismatch (torn or reordered write). Consumed, rejected. |
| 3 | BAD_OPCODE | Opcode not in the table. |
| 4 | RESERVED_OPCODE | Opcode exists but is RESERVED (HOME). |
| 10 | STOP_LATCHED | A stop is latched. |
| 11 | WDOG_TRIPPED | The host watchdog has tripped. |
| 12 | NOT_ARMED | Not armed. |
| 13 | ALREADY_ARMED | ARM while armed. DISARM, rewrite the config, ARM. |
| 14 | HOST_SILENT | ARM or CLEAR_FAULT while HOST_HB_AGE_MS exceeds the window. |
| 15 | NOT_RESET | CLEAR_FAULT ARG0 is not the current STOP_EPOCH: a stop event happened after the host read it. |
| 16 | FAULT_ACTIVE | CLEAR_FAULT while the fault condition is still present (CLONE-DEPENDENT). |
| 17 | CONFIG_INVALID | ARM refused: CFG_CHECK mismatch, a value out of range, a value above its CAP, or a CAP still 0. |
| 20 | BAD_MASK | AXIS_MASK is 0. |
| 21 | RANGE | SPEED or ACCEL is 0 or above the class ceiling. Never clamped. |
| 22 | VALVE_MASK | VALVE_SET mask is 0, or mask or value uses bits 8-15, or value has bits outside the mask. |
| 30 | LIMIT | Z target outside [CFG_Z_LIMIT_LO, CFG_Z_LIMIT_HI] (host-side duplicate, courtesy check). |
| 31 | COUNT_INVALID | The move needs a valid commanded count (see MOVE_ABS and MOVE_REL). |
| 32 | BUSY | The axis is moving. Overlap is rejected, never queued. |
| 33 | AXIS_FAULT | The axis has a latched fault. |

Codes are grouped (1-9 protocol, 10-19 state, 20-29 arguments, 30-39 axis) and never renumbered. A change that adds or renumbers anything changes `contract.layout_id` and needs a version note (section 11).

### Invariants (hold after every scan)

- ARMED implies STOP_LATCHED = 0, WDOG_TRIPPED = 0 and FAULT = 0.
- WDOG_TRIPPED implies STOP_LATCHED. FAULT implies STOP_LATCHED.
- STOP_LATCHED = 1 if and only if STOP_CAUSE != 0.
- FAULT = 1 if and only if FAULT_CODE != 0.
- AXIS_BUSY_MASK bit a = BUSY of AX_STATUS[a]; AXIS_FAULT_MASK bit a = FAULT of AX_STATUS[a].
- An axis that is BUSY is not DONE; an axis that is ABORTED has COUNT_VALID clear until SET_COUNT.
- VALVE_CMD and VALVE_STATE never have bits 8-15 set.
- ACK_SEQ changes only by +1 (mod 65536) per consumed command, and is 0 after boot.
- No mailbox word is ever written by the ladder after the first scan.

## 4. The command mailbox

### 4.1 SEQ rules

1. SEQ is 16 bits. next(s) = (s + 1) mod 65536. 0 is a valid SEQ.
2. The ladder looks at the mailbox only when `MB_SEQ` (D167) differs from `ACK_SEQ` (D107).
3. **SEQ == ACK_SEQ** is a retransmission of the last consumed command. It is ignored without re-execution and no status word changes.
4. **SEQ == next(ACK_SEQ)** is consumed in this scan: ACK_SEQ := SEQ and `ACK_STATUS` (D108) := accepted or rejected, `LAST_ERROR` (D109) := 0 or the reason. A rejected command is consumed too, so it can never be executed later when the state changes.
5. **Any other SEQ** is not consumed (the SEQ_GAP condition). `REJECT_SEQ` (D112) := SEQ. ACK_SEQ, ACK_STATUS and LAST_ERROR do not move, so the result of the last consumed command stays readable.
6. **A relative move runs only in the scan that consumes its SEQ**, and the ladder latches the staged AX_CMD values at that moment. It can never run twice, and rewriting AX_CMD later never changes a move in progress.
7. The ladder never writes a mailbox word after the first scan.
8. After a host restart or any reconnect the host **adopts**: next SEQ = next(ACK_SEQ).
9. The host keeps **one unconsumed command at a time**. A SEQ is bound to one command's content: after an ambiguous failure it resends identical content with the same SEQ, and never reuses a SEQ for different content.

### 4.2 The block-write rule

The mailbox is one contiguous block: OPCODE, AXIS_MASK, ARG0 to ARG3, CHECK, then SEQ as the last word (D160 to D167). The commit is the change of SEQ.

Whether a block write is atomic with respect to the scan is UNKNOWN (CLONE-DEPENDENT). Until the seller or bench T9 proves atomic block writes, **the contract requires the two-write form**:

1. write the AX_CMD words of the named axes (one request per axis);
2. write D160 to D166 in one request (7 words);
3. wait for the responses to 1 and 2;
4. write D167 alone, as a single-register write.

Payload and SEQ in one request is forbidden in v1. Changing that needs a version note and bench evidence.

### 4.3 The check word

`check = (0xA5A5 + sum of the words) mod 65536`, each word an unsigned 16-bit value. It covers, in this order: the SEQ value about to be written, OPCODE, AXIS_MASK, ARG0 to ARG3, then for each axis in AXIS_MASK in ascending order its six AX_CMD words in address order (TARGET low, TARGET high, SPEED low, SPEED high, ACCEL low, ACCEL high). The host writes it to `MB_CHECK` (D166); the ladder recomputes it from the live words when it consumes the command. A host sets AXIS_MASK to 0 for opcodes that take no axes; the mask always decides what the check covers, whatever the opcode.

- It detects **every single-word difference** (adding mod 2^16 is a bijection per word). A tear that changes several words is missed only when the changes cancel, about 1 in 65536 for unrelated payloads. It is a torn-write guard, not authentication.
- SEQ is covered so that a SEQ that lands ahead of its payload fails: the old payload's check was computed with the old SEQ.
- The seed makes a zeroed block invalid (check 0xA5A5, not 0).
- A mismatch is consumed and rejected with CHECK. Nothing was executed, so the host may resend with the next SEQ.
- `CFG_CHECK` (D158) covers D144 to D157 (14 words, address order). It is verified at ARM only.
- Test vectors are in `regmap.json` (`check_word.vectors`); every implementation (host, mock, ladder generator) must reproduce them.

### 4.4 Order inside one scan

Normative for the ladder body. Stop sources are judged **before** the mailbox, so a command that becomes visible in the same scan as a stop request is judged against the stopped state.

| Stage | Name | What happens |
|---|---|---|
| 0 | FIRST_SCAN_INIT | First scan only: initialise every contract word to its default, latch STOP (cause BOOT), publish, and end the scan. No mailbox evaluation, no motion, no valve-ON on this scan. BOOT_COUNT_LATCHED is read before it is touched, then incremented. |
| 1 | SAMPLE | Copy HOST_HB, STOP_REQ and the mailbox words into private registers once. Stages 2-4 use only the copies. |
| 2 | STOP_SOURCES | Consume STOP_REQ, evaluate the host watchdog, collect faults. Each is a stop event (section 5.1). Done BEFORE the mailbox, so a command that becomes visible in the same scan as a stop request is judged against the stopped state. |
| 3 | MAILBOX | Apply the SEQ rules and the rejection priority. When a command is consumed, copy the named axes' AX_CMD words once; compute the check word from that copy and latch the move from the same copy. Execute accepted non-motion commands; hand accepted moves to the axis drivers. |
| 4 | EXECUTE | Axis drivers produce pulses; valve outputs follow VALVE_CMD; the Z home inputs are copied. |
| 5 | PUBLISH | Write status words. Result group order: ACK_STATUS, LAST_ERROR, ERROR_AXIS, DONE_SEQ, REJECT_SEQ, then ACK_SEQ last. PLC_HB is the very last write. |

### 4.5 Opcodes

Numbers are stable and grouped (0-15 session, 16-31 axis, 32-47 valve). A zeroed mailbox is a NOP.

| Code | Name | Status | Gate | Reads | Errors it can return |
|---|---|---|---|---|---|
| 0 | NOP | DEFINED | always | none | none |
| 1 | ARM | DEFINED | arm_preconditions | config words D144-D158 | WDOG_TRIPPED, STOP_LATCHED, ALREADY_ARMED, HOST_SILENT, CONFIG_INVALID |
| 2 | DISARM | DEFINED | always | none | none |
| 3 | STOP_ALL | DEFINED | always | none | none |
| 4 | CLEAR_FAULT | DEFINED | clear_preconditions | ARG0 (STOP_EPOCH as the host last read it) | HOST_SILENT, NOT_RESET, FAULT_ACTIVE |
| 16 | MOVE_ABS | DEFINED | armed | AXIS_MASK, AX_CMD TARGET/SPEED/ACCEL | WDOG_TRIPPED, STOP_LATCHED, NOT_ARMED, BAD_MASK, RANGE, AXIS_FAULT, BUSY, COUNT_INVALID, LIMIT |
| 17 | MOVE_REL | DEFINED | armed | AXIS_MASK, AX_CMD TARGET/SPEED/ACCEL | WDOG_TRIPPED, STOP_LATCHED, NOT_ARMED, BAD_MASK, RANGE, AXIS_FAULT, BUSY, COUNT_INVALID, LIMIT |
| 18 | SET_COUNT | DEFINED | armed | AXIS_MASK, AX_CMD TARGET/SPEED/ACCEL | WDOG_TRIPPED, STOP_LATCHED, NOT_ARMED, BAD_MASK, AXIS_FAULT, BUSY |
| 19 | HOME | RESERVED | reserved | none | RESERVED_OPCODE |
| 32 | VALVE_SET | DEFINED | valve | ARG0 (valve mask, bits 0-7); ARG1 (value bits, inside the mask) | WDOG_TRIPPED, STOP_LATCHED, NOT_ARMED, VALVE_MASK |

- **NOP (0)**: No effect. Accepted in every state. Proves the ack path.
- **ARM (1)**: Preconditions, first failure wins: WDOG_TRIPPED, STOP_LATCHED, ALREADY_ARMED, HOST_SILENT, CONFIG_INVALID (CFG_CHECK ok; policy 0 or 1; 200 <= window <= 5000; Z lo <= hi; the four ceilings nonzero, each <= its CAP, no CAP 0). Effect: latch the config, set ACTIVE_WDOG_MS and ACTIVE_VALVE_POLICY, set ARMED. Moves nothing and switches nothing.
- **DISARM (2)**: Accepted in every state. Aborts every moving axis (ABORTED, COUNT_VALID cleared for those axes), clears ARMED. Does not latch a stop. Valves untouched.
- **STOP_ALL (3)**: Accepted in every state, so a state never refuses a stop (SEQ_GAP and CHECK can: the dedicated STOP_REQ word is the stop that has no protocol to fail). A stop event (section 5.1). Idempotent.
- **CLEAR_FAULT (4)**: If no stop, watchdog trip or fault is latched: accepted, no effect. Otherwise preconditions, first failure wins: HOST_SILENT, NOT_RESET (ARG0 != STOP_EPOCH), FAULT_ACTIVE. Effect: clear STOP_LATCHED, STOP_CAUSE, WDOG_TRIPPED, FAULT, FAULT_CODE, AXIS_FAULT_MASK and every axis ERR and FAULT bit. Does NOT arm, does NOT restore COUNT_VALID, does not touch valves, does not change STOP_EPOCH.
- **MOVE_ABS (16)**: For every axis in AXIS_MASK: go to TARGET (commanded count, pulses) at SPEED with ACCEL. All or nothing: if any axis fails, none starts. Needs COUNT_VALID on every named axis. Z: TARGET within [CFG_Z_LIMIT_LO, CFG_Z_LIMIT_HI]. TARGET == count is accepted and done at once.
- **MOVE_REL (17)**: For every axis in AXIS_MASK: move by the signed delta TARGET pulses at SPEED with ACCEL. All or nothing. Z with COUNT_VALID set: count+delta within the Z limits. Z with COUNT_VALID clear: accepted only for delta > 0 (up, toward the top; the host allows only up moves while a height is unknown, webui-server.ps1:6588-6596) and no limit check, since the count is unknown. R: accepted whatever COUNT_VALID. Runs only in the scan that consumes its SEQ, so it can never run twice.
- **SET_COUNT (18)**: Operator zero. For every named axis: commanded count := TARGET, set COUNT_VALID, clear ABORTED. SPEED and ACCEL are covered by the check word but ignored. The host sends it only when a person has declared the physical position. Axis must not be BUSY or in fault. All or nothing.
- **HOME (19)** (RESERVED): RESERVED. Always rejected with RESERVED_OPCODE. Blocked until the seller's manual and the bench results exist (the clone's zero-return behaviour, the Z home sensor type and polarity, the homing direction).
- **VALVE_SET (32)**: For each bit in the mask: set that VALVE_CMD bit to the value and drive the output. Bit n = nozzle n+1 vacuum valve. Mask 0, bits 8-15, or value bits outside the mask: VALVE_MASK. Turning any bit ON needs ARMED (WDOG_TRIPPED, STOP_LATCHED, NOT_ARMED otherwise). Turning bits OFF only (value & mask == 0) is accepted in every state: drop to safe. There is no blow valve and no blow command.

Rules fixed by this contract, and where they show: a command is refused while a stop is latched, while the host watchdog is tripped, or while not armed, **except** STOP_ALL, CLEAR_FAULT, DISARM and valve-drop-to-safe. Two more cells are open in every state for their own reasons: NOP (no effect) and ARM (it is the transition into armed, with its own preconditions).

### 4.6 Gating matrix

`accept*` means accepted if the further checks in the opcode text pass. `reject:X` returns error X. Columns are the state the PLC is in when the command is evaluated; "idle" is not latched and not armed.

| Command | Stop latched | Watchdog tripped | Idle | Armed |
|---|---|---|---|---|
| NOP | accept | accept | accept | accept |
| ARM | reject:STOP_LATCHED | reject:WDOG_TRIPPED | accept* | reject:ALREADY_ARMED |
| DISARM | accept | accept | accept | accept |
| STOP_ALL | accept | accept | accept | accept |
| CLEAR_FAULT | accept* | accept* | accept | accept |
| MOVE_ABS | reject:STOP_LATCHED | reject:WDOG_TRIPPED | reject:NOT_ARMED | accept* |
| MOVE_REL | reject:STOP_LATCHED | reject:WDOG_TRIPPED | reject:NOT_ARMED | accept* |
| SET_COUNT | reject:STOP_LATCHED | reject:WDOG_TRIPPED | reject:NOT_ARMED | accept* |
| HOME | reject:RESERVED_OPCODE | reject:RESERVED_OPCODE | reject:RESERVED_OPCODE | reject:RESERVED_OPCODE |
| VALVE_SET (all bits OFF) | accept | accept | accept | accept |
| VALVE_SET (any bit ON) | reject:STOP_LATCHED | reject:WDOG_TRIPPED | reject:NOT_ARMED | accept* |

A watchdog trip also latches a stop, so the two columns differ only in the error returned: WDOG_TRIPPED is reported first.

### 4.7 Rejection priority

When several things are wrong, the first in this list is the one reported (ARM and CLEAR_FAULT use the precondition order in their own entries). All-or-nothing: for a multi-axis command, one failing axis rejects the whole command and `ERROR_AXIS` (D110) names the first failing axis in ascending order.

1. SEQ_GAP (not consumed)
2. CHECK
3. BAD_OPCODE, RESERVED_OPCODE
4. state gate in this order: WDOG_TRIPPED, STOP_LATCHED, NOT_ARMED (opcodes whose gate is 'armed', and VALVE_SET with any bit ON)
5. argument checks: BAD_MASK or VALVE_MASK, then RANGE for every named axis in ascending order
6. per-axis checks in ascending axis order, per axis in this order: AXIS_FAULT, BUSY, COUNT_INVALID, LIMIT

### 4.8 What a host implementation must do

Normative for `host/plc_link.py` and for anything else that writes this map.

- **H1 (connect).** Read STATUS and CAPS. Refuse to go on if IF_MAGIC or IF_VERSION is wrong or LAYOUT_ID differs from contract.layout_id.
- **H2 (adopt).** On every connect and reconnect set next SEQ = (ACK_SEQ + 1) mod 65536. Reconnecting changes no PLC state: an armed PLC stays armed until the watchdog or a stop says otherwise, so the host treats an inherited session as unknown and either stops it or takes it over deliberately.
- **H3 (heartbeat).** A link worker independent of the request thread adds 1 to HOST_HB every host_hb_period_ms and starts before any command.
- *Note, 2026-11-02 (design, docs/HEAD-BACKEND.md §7.1): the host design's heartbeat beats only while the server's main thread renews a lease, the sidecar's self-check passes, and the PLC is armed with no stop since that ARM or a Reset window is open, so it departs from H3 and from §5.2's independent worker on purpose, and nothing beats while the host is disarmed and no Reset window (at most 60 s) is open. H3 itself is unchanged.*
- **H4 (send).** Two-write form: (1) write the AX_CMD words of the named axes, one request per axis; (2) write MB_OPCODE..MB_CHECK in one request; (3) wait for the responses to (1) and (2); (4) write MB_SEQ alone. Never send payload and SEQ in one block.
- **H5 (depth one).** One unconsumed command at a time. Send the next only after ACK_SEQ equals the last SEQ.
- **H6 (confirm read).** When ACK_SEQ first equals the SEQ sent, read the result group once more and use the second read: a block read may be torn, and the ladder does not rewrite the result words until the next command.
- **H7 (resend).** After a timeout or reconnect read ACK_SEQ. If it equals the SEQ sent the command was consumed (read ACK_STATUS and LAST_ERROR). If it is the SEQ before, rewrite identical content and the same SEQ, at most command_resend_max times. If it is anything else, the PLC restarted or another writer exists: handle it as H9 and adopt. A SEQ is bound to one command's content: never reuse it for different content. A rejected command is never executed later, so it may be re-sent with the next SEQ.
- **H8 (claims).** Never report a command as sent before ACK_SEQ equals its SEQ, as accepted before ACK_STATUS = 1, or a move as done before DONE_SEQ has reached the SEQ (serial compare, mod 65536), the axis DONE bit is set and its ABORTED bit is clear. Even then it is a commanded count.
- **H9 (restart detection).** Declare a PLC restart when BOOT_COUNT changed, or STOP_CAUSE reads BOOT after the host had seen the stop clear, or ACK_SEQ moved by anything other than 0 or +1 between two of this link's reads, or IF_VERSION or LAYOUT_ID changed. After a restart every count is unknown, every held part is presumed dropped, and no job resumes by itself.
- **H10 (link loss).** Declare the link lost after link_lost_after_missed_polls failed polls, or when PLC_HB is the same in two polls a period apart. Refuse new commands while lost.
- **H11 (reset).** Reset is a host act: read STATE and STOP_EPOCH, show the cause, then send CLEAR_FAULT with ARG0 = that epoch. A reconnect or a resumed heartbeat never clears anything. Then write the config, then ARM.
- **H12 (stop door).** On its own pre-opened connection write STOP_REQ = 1 twice with single-register writes, no read first, never anything else. Then read STATE, STOP_REQ and STOP_REQ_COUNT. Report ACKNOWLEDGED only when STOP_LATCHED is set, STOP_REQ reads 0 and this stop is evidenced as consumed (at least one write was acknowledged, or STOP_REQ_COUNT moved since the door last read it: a latch left by an earlier stop proves nothing); SENT, NOT CONFIRMED otherwise; NOT SENT when the write failed.
- *Note, 2026-11-02 (design, docs/HEAD-BACKEND.md §2.1, §6.3 and §7.3): the host design departs from H12 twice. On the server's death while armed, its sidecar writes STOP_REQ once on its heartbeat connection, which is idle once the server is dead while its main connection may be mid-transaction; in that case the watchdog starvation that follows anyway is the primary stop (unproven until G6), and this write is an extra. And its stop leg writes STOP_REQ once with no read first, sending the second write only if needed after reading the reply, where H12 writes twice before any read. H12 itself is unchanged. Separately, it departs from H15: the sidecar's stop generation moves only when the sidecar reads a stop signal (first the loopback nudge that the stop leg sends before STOP_REQ), so a command issued before a stop can still be written after it for longer than the microseconds H15 describes. Such a write that lands after the latch is refused under STOP_LATCHED if it is a move, a valve-on or a SET_COUNT. One that lands before it executes: the stop then aborts a move that is still running, while a valve-on under the hold policy and a SET_COUNT stay in effect. A valve-off is accepted even under the latch, so under hold an in-flight vacuum-off can still drop a held part. None of this is a safety function. H15 itself is unchanged.*
- *Status, 2026-11-03 (step S5, docs/HEAD-BACKEND.md §6.3).* The host's stop leg under H12 writes STOP_REQ once, and a second time only when no reply to the first has come within 50 ms (pending decision 16; 50 ms, not the 250 ms ack wait, because the readback window is 150 ms). Its verdict replays `plc_link._stop_readback` over the vectors in `head-plc/host/stop_leg_vectors.txt`. H12 itself is unchanged.
- **H13 (ownership).** The host writes only host-owned words and never writes a PLC-owned word.
- **H14 (stale command).** A command left UNCONFIRMED is re-driven (same SEQ, identical content) only within unresolved_max_age_s of the verdict (about two ack windows, GUESS) and only if no stop was requested since. Older, or after a stop, it is never re-driven as a side effect of an unrelated send: the host stops, then consumes it under the stop latch (plc_link.resolve_stale), then CLEAR_FAULT and ARM. A stop requested while the mailbox cannot be used goes through the stop door.
- **H15 (stop generation).** A command issued before a stop is never written after it: every send_stop() moves a stop generation, and a command whose generation is older is refused before its first write and is never resent. The window between that last look and the bytes leaving is microseconds and is covered by the PLC's own STOP_LATCHED refusal.
- *Status, 2026-11-03 (step S9, docs/HEAD-BACKEND.md §3.4 and §10).* Planned, not yet written: the sidecar answers `REQ` through the queued writer, with the dispatch refusals of §3.4 (`r8`, `busy`, `abort_hold`, `lease`, `unresolved`, and `token` for a Z-down move until S10) and `DROPPED why=stop` from H15's generation rule, and it reads the ST masks of §2.3. Nothing in this note changes H15, and no `REQ` reaches a PLC outside the mock until S9's code commit. [Superseded in place by the S9 code commit: the `REQ` path is written, its refusals are the ones named here, and the tests send it only to the mock PLC.] [Superseded in place by the step S10 status below: a Z move is admitted at receipt when no gantry token is held, and the Z-down `token` refusal named above is replaced by the gate of `docs/HEAD-BACKEND.md` section 5.2.]
- *Status, 2026-11-03 (step S10, docs/HEAD-BACKEND.md §5.1, §5.3 and §10).* The sidecar's token rules are written as section 5.1 states them, under `plc-sim` and `plc-bench` only: `TOK id=N want=G` is judged on receipt and answered with `GRANT` or `DENY`; `REL tok=G gepoch=E idle=1` releases only when `gepoch` matches; a `REQ` with `want=Z` on a Z axis is refused `token` while G is held; and the `LEASE` line gains `fit` and `r8ok`. Nothing here changes H3, H12, H14 or H15, and the PLC's own contract (this document's sections 1 to 10) is not touched. [Corrected in the S10 code commit: the server sends neither `TOK` nor `REL`, and it does not send the `LEASE` fields `fit` and `r8ok` yet, so the sidecar's defaults apply (all eight axes, no R8 declaration, which refuses a grant), and no grant is ever requested on the machine. The Z-down refusal that the status above calls replaced is still the S9 refusal in `headplc.ps1`. See `docs/SAFETY-RESIDUALS.md`, step S10 addendum.]
- *Status, 2026-11-03 (step S10b, docs/HEAD-BACKEND.md section 2.3, 5.1, 5.2 and 10).* The server now sends `TOK want=G` before a gantry motion, `REL` when the gantry has settled, `REQ want=Z` on every Z move (with the Z-down gate in front of a down move), and `LEASE` with `fit=` and `r8ok=`. No PLC contract change: a Z-down REQ is the same MOVE_ABS as before, and the sidecar refuses it with `token` while G is held. Under plc no gantry motion is granted until the Reset declaration of step S11 exists (decision 17, pending). See `docs/SAFETY-RESIDUALS.md`, step S10b. [Results, step S10c: the full suite passes 64 of 67 scripts. The three failures are the missing golden file and the Persian text for `gantry_board_zmc_owns_axes`, a code this step's S10b code adds; see `docs/HEAD-BACKEND.md` section 10.] [Superseded in place by the step S10d status line below.] [Superseded in place 2026-11-05 (combined review, docs group, item r1-80): "(decision 17, pending)" is out of date. Decision 17 is decided (option A, 2026-11-04: nozzles 5 and 7 are parked), and the Reset declaration of step S11 is written (step S11d, `Invoke-HeadInitPlc` in `headplc.ps1`: the operator's tick on the Reset dialog followed by `SET_COUNT 0`, and a host-side look for the parked nozzles 5 and 7). Nothing in this note changes a contract word, register or frame.]
- *Status, 2026-11-03 (step S10d, docs/HEAD-BACKEND.md section 10).* The Persian text of `gantry_board_zmc_owns_axes` is written in `REFUSAL_CODE_FA` and `VCAL_CODE_FA` in `webui/index.html`, pulled forward from step S13 and pending the owner's native review. No PLC contract changes and no frame changes. See `docs/SAFETY-RESIDUALS.md`, step S10d.
- *Status, 2026-11-03 (step S13, docs/HEAD-BACKEND.md section 10).* The lamp, the blow and purge refusals, the console caps, the `head_backend` field of `/api/machine` and the Persian texts are page and server strings. No HL1 verb is added or changed, no PLC contract changes and no frame changes. See `docs/SAFETY-RESIDUALS.md`, step S13.
- *Status, 2026-11-03 (step S11, docs/HEAD-BACKEND.md section 10, partial).* No HL1 verb is added, and no PLC contract changes. The plc checks of this step are local refusals, not sidecar lines: `z-zero-here` and `z-timing` answer refused under plc, the ARM and Reset routes name the arm check when Invoke-Arm refuses, and `Get-NozzleWorkGate` refuses on the PLC's COUNT_VALID bit and on the pending Z tickets. The sidecar verbs that the arm sequence needs (RESOLVE, ACKRESTART, and the queued ARM, CLEAR_FAULT and SET_COUNT) are not written. See `docs/SAFETY-RESIDUALS.md`, step S11.
- *Status, 2026-11-03 (step S9b, docs/HEAD-BACKEND.md §2.3 and §10).* The sidecar's restart classification is written as §2.3 states it, except that it runs at each process's first link-up (departure 2 of (2026-11-03 (software, nothing fitted) - step S9b) in `docs/SAFETY-RESIDUALS.md`). The sidecar reports `UNRESOLVED seq=S op=OP id=none` for a SEQ written but not consumed, and `RESTART ... lost_outcome=...` in both cases, and it refuses every later `REQ` with `why=unresolved` until its process ends. Nothing in this note changes H14 or H15. How an unresolved SEQ is cleared is not written and is open (`docs/HEAD-BACKEND.md` §11.1). [Superseded in place by the step S11b note below.]
- *Status, 2026-11-04 (step S11b, docs/HEAD-BACKEND.md section 2.3, 11.1 and 12.22).* The sidecar answers `REQ` for ARM, CLEAR_FAULT and SET_COUNT through the queued writer, and `RESOLVE`, `ACKRESTART` and `SUSPECT` on its link worker. No PLC contract changes and no frame changes: each is the same mailbox command as before, sent under the same SEQ rules (a lost SEQ is re-adopted as `next(ACK_SEQ)`, H2, once the PLC has consumed it). A SEQ that a previous sidecar left written and not consumed is waited for, not re-driven: the sidecar does not hold its AX_CMD words, and a scanning PLC takes it at its next scan under whatever state the PLC is in then. Once ACK_SEQ reaches it the sidecar reports it consumed with an unknown outcome, and clears it only on an operator's RESOLVE (decision 22, option A, pending). Nothing in this note changes H2, H5, H7, H11, H14 or H15. See `docs/SAFETY-RESIDUALS.md`, step S11b.
- *Status, 2026-11-04 (step S11c, docs/HEAD-BACKEND.md section 4.2).* The sidecar's `ST` line to the server gains two words at its end, `awdog=<ACTIVE_WDOG_MS>` (D117) and `afm=<AXIS_FAULT_MASK>` (D120). `awdog` is the window in force, which the arm sequence compares with the window it sent after ARM; the existing `wdog` word is the WDOG_TRIPPED flag and is not changed. `afm` names the axis or axes of a latched fault in the text the arm sequence refuses with. Both are read from registers the sidecar already reads. No PLC contract, register, mailbox command or frame changes. Nothing in this note changes H2, H5, H7, H11, H14 or H15. See `docs/SAFETY-RESIDUALS.md`, step S11c.
- *Status, 2026-11-04 (step S11d, docs/HEAD-BACKEND.md section 4.2).* No HL1 verb, sidecar line, PLC register, mailbox command or frame is added or changed. The server now sends, over the existing REQ path, a `MOVE_ABS` to 0 over the Z axes it raises by count (never an axis above a count of 0, never axis 4 or 6), one `SET_COUNT` with `val=0` over the axes a person has declared at their top (COUNT_VALID clear when sent, never axis 4, 6, 12 or 14), and one masked `VALVE_SET`. These are the same operations as before, sent in the order of the design. `SET_COUNT` stays the host's alone to send, and the PLC takes the value as the operator's word (residual 13): the contract does not check it. A `MOVE_REL` upward on an axis whose COUNT_VALID is clear (the assisted raise) is sent only when `plc.abort_run_on_max_mm` is set, and it is not set. See `docs/SAFETY-RESIDUALS.md`, step S11d.
- *Status, 2026-11-04 (step S11e, docs/HEAD-BACKEND.md section 4.5).* No HL1 verb, sidecar line, PLC register, mailbox command or frame is added or changed. The server now sends the existing `SUSPECT axes=...` line (without an `id`, which section 2.3 of the design allows) and reads the sidecar's mask back from the `suspect=` word of `ST`, and it sends `SET_COUNT` with `val=0` over a suspect axis whose COUNT_VALID is set, where the plain Reset sent it only over an axis whose COUNT_VALID was clear. The PLC's contract is unchanged: `SET_COUNT` is still the host's alone to send, and the PLC takes the value as the operator's word (residual 13). An axis that is suspect on the host keeps COUNT_VALID on the PLC (residual 10), and nothing on the PLC side learns that it is suspect. See `docs/SAFETY-RESIDUALS.md`, step S11e.

## 5. Stop, watchdog, boot, valve policy

### 5.1 Stop events and what a latch does

A stop event is any of: STOP_REQ consumed (cause STOP_REQ); STOP_ALL accepted (cause STOP_CMD); watchdog trip (cause WATCHDOG); axis or ladder fault (cause FAULT). On every stop event the ladder:

- STOP_EPOCH += 1 (mod 65536) on every event, including events while already latched.
- STOP_LATCHED = 1; STOP_CAUSE = the cause only if it was 0 (first cause kept).
- Every moving axis: pulses commanded to cease; BUSY = 0, DONE = 0, ABORTED = 1, COUNT_VALID = 0. Idle axes keep COUNT_VALID. Whether the pulse train decelerates or is cut, and how many pulses follow, is CLONE-DEPENDENT.
- ARMED = 0.
- Valves per ACTIVE_VALVE_POLICY: DROP = all 8 outputs OFF and VALVE_CMD = 0; HOLD = unchanged.
- No Z retract, no motion of any kind: a stop is not motion (webui-server.ps1:8444-8445).

While a stop is latched only the open commands are accepted (section 4.6). **A latched stop is cleared only by CLEAR_FAULT after an explicit host reset**: the host reads `STATE` (D104) and `STOP_EPOCH` (D113), shows the cause, and sends CLEAR_FAULT with ARG0 = that epoch. If any stop event happened after the host read the epoch (for example the stop door fired), the epoch differs and the clear is refused with NOT_RESET. A reconnect, a resumed heartbeat or a PLC STOP-to-RUN never clears a latch (a STOP-to-RUN is a boot: section 5.3).

`STOP_REQ` (D141) is the dedicated bit form of STOP_ALL. It needs no SEQ, no check and no mailbox, so the stop door writes one word on its own connection. The ladder consumes it by **subtracting the value it read** (not by writing 0), so a write that lands between the read and the clear is not lost; a stop request is never refused. STOP_ALL through the mailbox can still be refused for protocol reasons (SEQ_GAP, CHECK), which is why the door uses the dedicated word.

### 5.2 Host watchdog

- The ladder measures the time since `HOST_HB` (D140) last changed (`HOST_HB_AGE_MS` (D116)). It trips when the age is **greater than** `ACTIVE_WDOG_MS` (D117), in every state, from the first scan.
- A trip sets WDOG_TRIPPED and is a stop event (cause WATCHDOG).
- A heartbeat that resumes does nothing. Only CLEAR_FAULT clears WDOG_TRIPPED, and CLEAR_FAULT and ARM are refused with HOST_SILENT while the age is over the window.
- Window: default 500 ms, allowed 200 to 5000 ms (GUESS, tune at bench T9). The window in force is the default until the first ARM and then the value ARM latched.
- The heartbeat must come from a worker independent of the request thread (host rule H3). It still does **not** catch a hung request thread or cycle executor: that worker keeps beating while, for example, a nozzle is left down. Only the stop door or the E-stop catches that.

### 5.3 Boot (the first scan)

Every boot, whatever the retention, including a STOP-to-RUN transition, ends up here. Normative for the ladder:

- STATE = STOP_LATCHED (0x0002); ARMED, WDOG_TRIPPED and FAULT are 0. PLC_HB = 0. Defaults in the register table are what stage 0 writes: the publish of the same scan then sets RUN_ALIVE and adds 1 to PLC_HB, so the first host read sees STATE 0x0003 and PLC_HB 1.
- STOP_CAUSE = BOOT, STOP_EPOCH = 1, ARMED = 0, FAULT_CODE = 0.
- ACK_SEQ = 0, ACK_STATUS = 0, DONE_SEQ = 0, REJECT_SEQ = 0, LAST_ERROR = 0, ERROR_AXIS = 0xFFFF.
- Host-owned words (HOST_HB, STOP_REQ, CFG_*, mailbox including MB_SEQ, AX_CMD) are written to their defaults, so retained memory can never replay a command: MB_SEQ == ACK_SEQ == 0 after the first scan.
- Every axis: STATE = 0 (COUNT_VALID clear, not BUSY), ERR = 0, COUNT = 0.
- All pulse output off.
- Valves: the policy in force at the first scan is the regmap.json default of CFG_VALVE_POLICY, because no host has written anything yet (so changing the owner's decision means changing that default and regenerating the ladder, not only the host's config). Under DROP all 8 outputs are driven OFF and VALVE_CMD = 0. Under HOLD the ladder does not write the valve outputs, VALVE_STATE reads back whatever the outputs are, and VALVE_CMD is set equal to VALVE_STATE so the command word never contradicts the outputs. The output state at power-up is CLONE-DEPENDENT and unmeasured (gate G3): the host never assumes a part is held after a boot.
- BOOT_COUNT_LATCHED += 1; BOOT_COUNT = BOOT_COUNT_LATCHED.
- HOST_HB_AGE_MS starts at 0 and counts from the first scan.

After a boot the host sees STOP_CAUSE = BOOT, ARMED = 0 and every axis without a valid count. It declares a restart (rule H9), presumes every held part dropped, and resumes nothing by itself. `BOOT_COUNT` (D115) may read 1 after every boot if nothing is retained, so it is never the only restart signal.

A PLC that boots with no host connected shows WDOG_TRIPPED within one window (the watchdog runs from the first scan). That is normal: the first host session clears it with CLEAR_FAULT together with the BOOT stop.

### 5.4 Valve policy (PENDING OWNER DECISION)

- `CFG_VALVE_POLICY` (D144): 0 = hold, 1 = drop. **Default 0 (hold)**, because the repo's stop deliberately does not close a vacuum or drop a held part (`webui-server.ps1:8444-8445`), and the E-stop cuts motor power, not pneumatics (`docs/SAFETY-RESIDUALS.md:139-140`). This is a default, not a decision: it is **PENDING OWNER DECISION**.
- Under drop a stop switches all 8 vacuum valves OFF; a 3/2 normally-closed valve de-energised vents, so every held part falls (INFERRED, no datasheet).
- **HOLD holds only while the ladder scans.** It is the ladder not writing the valve outputs. When the CPU is in STOP, has faulted or has been reset by its own watchdog, no ladder runs and the pins do whatever the clone's hardware does (UNKNOWN, gate G3, bench T3): a valve that was ON may stay ON, drop, or follow a retained image. The first-scan HOLD rung captures the policy's valve image from the Y40-Y47 output image, which on a real FX3U is cleared at power-up and at STOP to RUN (INFERRED, UNVERIFIED on the clone), so after a restart the valves most likely come up OFF. HOLD is not persistence across a reboot, and the host must not treat a held part as held after any PLC restart.
- Under hold a stop leaves them as they are. v1 has **no time bound on a hold**: valves stay energised until a host command, a PLC power loss or a restart (the valve label reads 100%ED, `docs/HARDWARE-FINDINGS.md:56`; the clone output's continuous rating is UNKNOWN, CLONE-DEPENDENT output state).
- "All off" is not automatically the safe target. On a sink output with energise-to-disable drivers it means enabled and holding; the per-line target state is defined first from this decision and the drivers' enable polarity (gate G3).
- The policy at the first scan is the regmap.json default (nobody has written a config yet). If the owner decides drop, change that default and regenerate the ladder; writing 1 from the host only covers sessions after an ARM.
- `VALVE_STATE` (D122) is a read-back of the output image: not coil voltage, not current, not vacuum, not air state.
- *Note, 2026-11-03 (host design, docs/HEAD-BACKEND.md §6.6; step S14, partial): nothing in this section changes. The host reads the policy it writes into CFG_VALVE_POLICY from `plc.valve_policy_on_stop` (absent means hold, only `hold` and `drop` are valid) and refuses drop unless `gates.G3` of `docs/HEAD-PLC-GATE.json` is the string `pass`; the committed gate says `open`. After an ARM the host is to compare ACTIVE_VALVE_POLICY (D118) with the configured policy and treat any difference, or an unreadable D118, as a mismatch. That check is written as a function and the arm sequence that would call it is not written. A readback of 0 after a hold ARM is also what an unwritten config leaves, because 0 is the default. The decision above stays PENDING OWNER DECISION.* [Superseded in place 2026-11-05 (combined review, docs group, item r1-80): "the arm sequence that would call it is not written" is out of date. The arm sequence is written (step S11c, `Invoke-HeadPlcArm`) and calls the D118 comparison after ARM, as the S14b note below says. The sentence "The decision above stays PENDING OWNER DECISION" is not touched by this mark.]
- *Note, 2026-11-04 (host, docs/HEAD-BACKEND.md §6.6; step S14b): nothing in this section changes, and no word, register or ladder rung is added. The arm sequence now calls the D118 comparison after ARM (step S11c) and refuses on a difference. The host shows the configured policy, whether D118 read back as it, and a disagreement, in `/api/status.head_plc.valve_policy` and on the page. Under drop the host's Reset keeps no nozzle open and clears its valve beliefs only on a VALVE_STATE readback of 0. A D118 of 0 is still the value after a hold ARM, at the ladder's first-scan default and when the config write never landed, so the host cannot tell them apart; telling them apart would need a ladder word that is not a default, which is not done. The decision above stays PENDING OWNER DECISION.*

## 6. Timing (all GUESS: design values to tune at bench T9, not measurements)

| Name | Value | Meaning |
|---|---|---|
| host_hb_period_ms | 100 | Host heartbeat period (link worker). |
| wdog_min_ms | 200 | Smallest allowed watchdog window (2 x heartbeat period). |
| wdog_default_ms | 500 | Default watchdog window. |
| wdog_max_ms | 5000 | Largest allowed watchdog window. |
| status_poll_ms | 100 | STATUS group poll period. |
| status_poll_while_command_pending_ms | 50 | STATUS poll period while a command is unconsumed. |
| axis_poll_busy_ms | 100 | AXSTAT poll period while any axis is BUSY. |
| axis_poll_idle_ms | 500 | AXSTAT poll period otherwise. |
| link_lost_after_missed_polls | 3 | Failed polls before the link is declared lost (about 300 ms). |
| ack_wait_timeout_ms | 250 | Wait for ACK_SEQ before the resend procedure (H7). |
| command_resend_max | 2 | Resends of one SEQ. |
| stop_door_writes | 2 | STOP_REQ writes per stop, no read first. |
| hb_age_resolution_ms_max | 10 | Requirement on the ladder: HOST_HB_AGE_MS resolution no coarser than this (CLONE-DEPENDENT timer). |

- All values are design values to tune on the bench (T9), not measurements. The scan time, the request-per-scan behaviour and the Ethernet latency of the clone are UNKNOWN.
- Rule of thumb, GUESS: the watchdog window is at least 2 x the heartbeat period and at least 10 x the worst scan time seen at T2.
- The window must also survive one slow heartbeat request: a beat that times out takes request_timeout (the host default is 250 ms), so a window at wdog_min_ms (200 ms) cannot be honoured under any network hiccup. At bench T9 choose request_timeout below the window and the window at least 2 x host_hb_period_ms + request_timeout; plc_link records WDOG_MARGIN when a configured window is below that. The heartbeat worker runs at a fixed rate, not at beat time plus a pause.

## 7. What the replaceable motion body must provide

The contract fixes the interface to the per-axis driver and nothing about how it makes pulses. Any body that honours this can be swapped in:

- **In, per axis:** start (a signed pulse count, a direction, SPEED, ACCEL, already validated by the supervisor), stop-now.
- **Out, per axis:** busy, done, pulses issued (the commanded count), fault code (0 or a FAULT_CODE value).
- Stop-now ceases pulse output. Deceleration or abrupt cut, and the pulses that follow, are CLONE-DEPENDENT and must be documented by bench T8.
- If the clone cannot run the requested axes at once with independent starts and ramps (gate G4), the body rejects what it cannot do, with RANGE for an unrealisable SPEED or ACCEL; it never substitutes silently. (The best-estimate bench build cannot answer RANGE from the body and faults the axis with PULSE_ENGINE instead; section 7.2 states the deviation.)

### 7.1 The ramp register is a time in milliseconds: four options, none chosen (added 2026-11-02)

**What the documents say (DOC; detail in `docs/HARDWARE-FINDINGS.md` sections 25.3 and 25.4).** Each pulse channel has an acceleration time register (offset +8 of its block, `D8348` for Y0) and a deceleration time register (offset +9, `D8349` for Y0), both **in milliseconds**. The table gives one cell each and does not state the word width. The manual's pages disagree on which of the two is which (p.56 against pp.68 to 70); the factory table is the basis, and a swapped pair is a bench check. `M8338` switches acceleration and deceleration on or off for all channels at once, and with it OFF a frequency change takes effect with no ramp (p.59). What the ramp time spans is **not stated**: from base speed to the channel's maximum speed (INFERRED), or from base speed to the speed of the instruction in hand (the other reading). The contract's `ACCEL` is pulses/s^2, so a move of `SPEED` v with acceleration `a` would need, under the first reading, a time near 1000 x (Vmax - Vbase) / a ms, and under the second near 1000 x (v - Vbase) / a ms. Those two formulas are the only conversions the facts allow, they differ, and nobody knows which one the clone follows. Neither is implemented, and no number in this repository is derived from either. (Corrected 2026-11-02, review: that holds for the canonical build only. The best-estimate bench build `ladder/head_v0.guess.il.txt` writes t = ceil(1000 x SPEED / ACCEL) ms to both ramp registers (+8 and +9) on every move. That is both formulas at once, because the same build writes 0 to the base speed (+2) and the move's own `SPEED` to the maximum speed (+3), see the next paragraph and section 7.2. The canonical build `ladder/head_v0.il.txt` implements neither, and which reading the clone follows is still unknown.)

**Why this has to be said now.** `ladder/gen_axis_blocks.py` accepts only `ramp_reg_unit = "pulses_per_s2"` and writes one 32-bit value per axis, and `axis_pins.json` leaves `ramp_reg` null, so module B is refused today. That refusal is the safe default and also the de facto rejection of every ms-ramp clone: no ramp number can reach a drive from this repository. (Corrected 2026-11-02, review: that held when this paragraph was written and holds for the canonical table only. Since 2026-11-02, later still, the generator also accepts `ramp_reg_unit = "ms"`, and the best-estimate bench build `ladder/head_v0.guess.il.txt` writes a ramp time into the channel block of the axis on every move, see section 7.2. So a ramp time can now reach a channel of the PLC from this repository, through that build only. The same build sets base speed 0 and the maximum speed to the move's own `SPEED`, which makes the two formulas above give the same time, and that time is what it writes. The canonical `axis_pins.json` is still refused, and `ladder/head_v0.il.txt` has no module B.)

**The options.** The choice is a decision of the bench stage and of the owner, and it waits for bench T5 (one axis at a time), T15 (channel blocks: which of the two registers is which, what the ramp spans) and T7 (independent ramps). It is **not made here**, and none of the four is the default.

| Option | What it is | What it needs first | What it costs |
|---|---|---|---|
| A. Convert in the ladder | The body turns `ACCEL` and `SPEED` into a time with one of the two formulas above, clamps to the register range, and answers RANGE when the result falls outside it | which span the clone follows, the register width and range, the maximum-speed and base-speed registers of each channel, and that the ramp is independent per channel | a 32-bit divide per start in a program of unknown size, and a rounding error that makes the realised acceleration differ from the requested one. The realised value must be reported to the host through `CAP_*_MAX_ACCEL`, never assumed |
| B. Reject | The body rejects every move with RANGE because ACCEL cannot be realised, and only the fixed-rate PLSY bench blocks run | nothing | no production motion; this is where the repository stands today |
| C. One fixed ramp per class | The ladder writes one bench-chosen time per class (Z, R) at boot and accepts only an `ACCEL` equal to the value that time realises, else RANGE | the bench measurement of the realised acceleration at the speeds in use (T5, T7), and the SPEED-dependence if the span follows the move's speed | the host loses a free ACCEL per move; the realised value goes into the `CAP_*_MAX_ACCEL` words |
| D. Change the contract | `AX_CMD[a].ACCEL` becomes a ramp time in ms (or a new word is added) | an owner decision, and a docs-first entry | any change of a word's meaning changes the layout id 0x0195 (405), `regmap.json`, `plc_link.py`, the mock and the tests. **Nothing in this update touches them** |

Whichever option is chosen later, three things hold now: the body never substitutes a ramp silently; `D8348` is never entered as a pulses/s^2 register; and an unknown span is reported as unknown. The same shared-flag caveat applies to all four: `M8338` is one flag for all 16 channels, so a ladder that clears it for one axis clears it for every axis.

### 7.2 Option A as written for the best-estimate bench build (added 2026-11-02, later still): written so the bench can test it, not chosen for the head

**Status.** On the owner's instruction to write the whole program with each unknown at its closest estimate (`docs/SAFETY-RESIDUALS.md`, 2026-11-02, later still), option A of section 7.1 is implemented in `ladder/gen_axis_blocks.py` (`ramp_reg_unit = "ms"`) and used by the best-estimate build `ladder/head_v0.guess.il.txt` only. **It is not the choice section 7.1 waits for.** That choice stays with the bench stage and the owner, after T5, T15 and T7. `ladder/axis_pins.json` keeps its bench facts null and the generator still refuses it without `--guess`. The ranges below are those of `ladder/axis_pins.guess.json`: the speed range is DOC (`docs/HARDWARE-FINDINGS.md` §25.5), the count range is labelled DOC in the guess file with the manual's pp.51 to 54 as its only citation (no section of `docs/HARDWARE-FINDINGS.md` §25 records it; corrected 2026-11-02, review), and the ramp time range is a GUESS.

**How the open questions of 7.1 are taken out of the result, not answered.**

- Both ramp words of the channel block, `+8` and `+9`, get the **same** time, so whether the manual or the factory table names them correctly changes nothing.
- The block's maximum-speed register (`+3`, 32 bit) is set to the move's own `SPEED` and its base speed (`+2`) to 0, so "base to maximum" and "base to the move's speed" are the same span. Whether the pulse engine reads these words at all is a bench question (T15).

**Per move, in the scan that receives the request (module B, per axis a):**

1. `t = ceil(1000 x SPEED / ACCEL)` ms, computed as `(1000 x SPEED + ACCEL - 1) DIV ACCEL` with `DMUL`, `DADD`, `DSUB` and `DDIV` into private words. It is exact: module A has already refused `SPEED` or `ACCEL` of 0 or above the class ceiling (RANGE), and the generator refuses a table where `1000 x speed_hz_max + ACCEL ceiling` reaches 2^31.
2. Refuse (reason 1) if `SPEED` is outside 10 to 200,000 Hz, `|DELTA|` is above 999,999, `ACCEL` is above 4,000,000 pulses/s², or `t` is outside 50 to 5,000 ms. A zero delta never reaches module B (module A completes it at once). Then refuse (reason 4, `REASON_BUSY`, added 2026-11-02 after a review) if the channel's hardware busy flag is already ON in this request scan, for example because the previous pulse train is still decelerating after an abort. A request that reason 1 has already refused keeps reason 1.
3. Otherwise write base := 0, maximum := `SPEED`, `+8` := `t`, `+9` := `t`, and release the channel's pulse stop command flag (`+9` of its M block).
4. Read the four words back in the same scan; refuse (reason 2) if any did not keep its value. This cannot detect a word that kept its value but is not the one the pulse engine uses (the COM2 overlaps of `docs/HARDWARE-FINDINGS.md` §25.4).
5. Hand the speed and the signed count to `DDRVI` and set BUSY. The drive contact closes from the next scan.
6. Refuse (reason 3) if the channel's busy flag has not risen within the start timeout (200 ms, GUESS).

**Reason 4 and the pulse-seen latch (added 2026-11-02, review). This is what the best-estimate build does, a GUESS-level build written by this repository; it is not a fact about the board.** Module A refuses a move to an axis whose contract BUSY bit is ON (BUSY 32), but an abort clears that bit at once (section 5.1), while opening the drive contact is a decelerated stop (DOC, `docs/HARDWARE-FINDINGS.md` §25.7), so the channel's hardware busy flag can stay ON until the old train has ended. The documents also say that no positioning instruction naming an output can start while its busy flag is ON (DOC, §25.7). As first written, module B could take that old busy flag for the new move's start, and the end of the old train would then have been reported as FIN for a move that had not pulsed. The build now refuses such a request with reason 4. The effect is the same path as reason 1: `PFAULT` of the axis, then FAULT_CODE PULSE_ENGINE (1) at the next scan, reason 4 left in `D1100+a`, and DONE and ABORTED cleared (module A clears both when it accepts the move, and the refused axis never becomes BUSY, so the stop that follows does not set its ABORTED). In addition, the pulse-seen latch, which the completion and the start timeout use, may only be set in a scan where the drive rung can have run: its rung carries `ANI` of the REQ coil, so a busy flag that is ON in the request scan is never taken as this move's start. How long a channel stays busy after an abort, and whether the `+9` pulse stop command ends a train at once, are UNKNOWN until bench T8 and T15. A host that sends the next move of an axis while its old train still runs takes a latched PULSE_ENGINE stop.

**The realised acceleration** is `1000 x SPEED / t`. Rounding `t` up keeps it at or below the request, and with `t` at least 50 ms it is above 98 % of the request (`t < x + 1` where `x = 1000 x SPEED / ACCEL > 49`). The ceiling words `CAP_Z_MAX_ACCEL` and `CAP_R_MAX_ACCEL` of this build hold 4,000,000, the largest acceleration the build can realise (1000 x 200,000 / 50); they are guesses about the pulse engine and say nothing about what Z or R can survive.

**The window a host must keep.** With the guessed ramp range: `SPEED x 1000 / 5000 <= ACCEL <= SPEED x 1000 / 50`, together with 10 <= `SPEED` <= 200,000 and `|DELTA|` <= 999,999. At the assumed Z speed of 1,000 pulses/s (`docs/HEAD-PLC.md` §2.1) that is `ACCEL` from 200 to 20,000 pulses/s²; at the assumed R speed of 5,900 pulses/s, from 1,180 to 118,000. **No host rule for this window exists**: `host/plc_link.py` and `host/mock_plc.py` are unchanged. (Overtaken later the same day: the bench driver `tools/plc_bench.py` checks this window before it sends a move, and `host/mock_plc.py` models the build's refusal with `body="guess_ms"`. `host/plc_link.py` still has no rule. See the section 12 row.)

**A deviation from section 7, stated.** Section 7 asks the body to reject an unrealisable `SPEED` or `ACCEL` with RANGE. In this build it cannot: RANGE is a mailbox rejection decided by module A before the body runs, and module A is not changed for a guess. So a move that module A accepts and module B cannot realise is **accepted and then faulted**: `PFAULT` of the axis gives FAULT_CODE PULSE_ENGINE (1), which is a stop event (section 5.1, cause FAULT): every moving axis is aborted, ARMED is cleared, and the host must CLEAR_FAULT. Nothing is substituted, clipped or split. The reason is kept in a private word for the GX Works2 monitor only; the contract does not carry it.

| Private word | Meaning |
|---|---|
| `D1100+a` | Reason of the last refusal of axis a: 0 none (cleared at each request), 1 range, 2 read-back, 3 start timeout, 4 channel busy flag already ON in the request scan (`REASON_BUSY`, added 2026-11-02, review) |
| `D1072+a` | Last ramp time `t` of axis a, ms |
| `D1064` to `D1071` | Scratch: the DMUL product and the DDIV quotient and remainder |

**Ramp enable and abort (both GUESS).** `M8338` is held ON every scan (one flag for all 16 channels; OFF would mean a frequency change with no ramp). An abort opens the drive contact (a decelerated stop, DOC) and sets the channel's `+9` pulse stop command flag, expected to stop the train at once as on the original FX3U. The flag stays set until the next move of that axis releases it. Bench T8 measures what each does; if the flag means something else on this clone, the build is wrong in that line and nothing is wired before T8.

**Channels Y4 and Y6 (axes 4 and 6, Z5 and Z7) and bench rule R8 (added 2026-11-02, review).** Two channel blocks coincide with the COM2 registers of the maker's manual: the Y4 block `D8410` to `D8419` overlaps the RS2 channel-2 words `D8410` to `D8416` and the read-only display `D8419` (scope unstated), and `D8438`, the `+8` word of the Y6 block, is the COM2 error code (DOC against DOC, no basis chosen, `docs/HARDWARE-FINDINGS.md` §25.4; the manual does not name `D8417` or `D8418`). On a move of those channels this build writes `D8412`, `D8413`, `D8418` and `D8419` (axis 4; `D8413` is a 32-bit write, so `D8414` is written with it) and `D8438` (axis 6). Bench rule R8 (`docs/HEAD-PLC.md` §6.1) allows no COM2 setting until the bench shows what `D8410` to `D8419`, `M8438` and `D8438` hold, so those words are treated as read-only. Until hamed resolves the COM2 collision (row T15-14 of `bench/RESULTS-FA.md`) and changes R8, no move on axis 4 or 6 goes through the best-estimate build: `tools/plc_bench.py` refuses MOVE_REL, MOVE_ABS and the T18 card on axes 4 and 6 with a message that names R8 and the COM2 words, with no override, and it still reads the status of those axes. The build itself still holds the motion rungs of both axes and does not refuse such a move, so any other writer (GX Works2, a host) can still request one.

**What this section does not change.** The word map, `regmap.json`, the layout id 0x0195 (405), every opcode, code and rejection order, and module A apart from the four ceiling lines of the guess build. The canonical `ladder/head_v0.il.txt` keeps its ceilings at 0, so ARM stays refused there.

## 8. What the contract does NOT provide

1. No safety function. Heartbeat, watchdog, latch and gating are interlocks inside an uncertified device with opaque firmware. They work only while the ladder, the scan, the pulse engine and the outputs all work. The E-stop is the only stop known to cut power and it needs a person.
2. The stale-frame window between the main connection and the stop door is narrowed, not closed. STOP_REQ is judged before the mailbox in the same scan, so a late command is refused at the device, but a command consumed in an earlier scan has already started, and the two TCP connections have no ordering guarantee.
3. A hung request thread or cycle executor (for example a nozzle left down) is not detected: the independent link worker keeps the heartbeat alive. Only the stop door or the E-stop catches that.
4. COUNT is a commanded count, not a measured position. Z and R are open loop, lost steps are invisible, and Z height remains a belief.
5. No controller-enforced travel limit. The Z limit words are a host-side duplicate. The PLC's own forward and reverse limit flags (`M8343`, `M8344` for Y0, and one pair per channel) are program bits: the manual never says a physical input feeds them (DOC, `docs/HARDWARE-FINDINGS.md` section 25.7), so a limit sensor stops nothing unless the ladder copies it into the flag, and then the stop is a deceleration that sets `M8329`. Even then it is an interlock in an uncertified device, not a limit.
6. No vacuum feedback and no valve air state. VALVE_STATE is an output image.
7. No blow or purge valve and no blow command: the host refuses blow (blow_polarity_unproven, webui-server.ps1:5312).
8. No HOME (RESERVED), no lamp output, no driver enable lines, no vision, no knowledge of the gantry. The Z-down-while-gantry-moving interlock stays host-side (Get-NozzleZDownRefusal, webui-server.ps1:6493).
9. No authentication. Anything that can reach the PLC's Ethernet port can write any word, STOP_REQ and the mailbox included. Keep the head NIC isolated permanently.
10. It does not say what the E-stop removes on the head (driver supply, valve supply, pump, a held part): unrecorded (gate G0).
11. A stop over this link reaches only this PLC. The ZMC and the gantry board need their own legs, and the per-command (not per-link) arm gate and admission gap stays open.

## 9. Clone-dependent items the contract assumes nothing about

| Item | What the contract says |
|---|---|
| Pulse instruction family | Nothing. Only the axis-driver interface (section 7) is fixed. Which instruction (PLSY, PLSV, DRVI, DRVA, ZRN, DSZR or a maker-specific one) moves a pulse train is the ladder body's business. |
| Pulse pins and header | Nothing. Which header or Y point carries PUL and DIR of which axis, their levels and pinout, is a wiring fact in the ladder I/O table (gate G2). The maker's diagram now gives the pairing (pulse Yn with direction Y(n+0o20), 16 channels, DOC) and the label order `DIR+ DIR- PUL- PUL+`; the physical pin order, the level and the drive current are still UNKNOWN (section 9.1). |
| Ramp units | ACCEL is pulses/s^2 at the contract. The ladder converts to the clone's ramp unit and must reject (RANGE) what it cannot realise. **No conversion is chosen for the head.** The clone's ramp registers are times in ms (DOC): the options and what each needs are in section 7.1, and the choice waits for the bench. Option A is written for the best-estimate bench build only, so the bench can test it (section 7.2). |
| Count readback registers | COUNT is a commanded count. Whether it is read from a pulse counter, or computed by the ladder, and its width and reset behaviour, are not specified. |
| Output state at STOP, power-up, CPU or watchdog fault, Ethernet loss | Nothing. UNKNOWN until bench T3. The contract defines what the ladder writes, never what the pins do when the ladder is not running (gate G3). A glitch pulse on PUL at those transitions is not excluded. |
| Pulse behaviour at a stop | Nothing about deceleration, pulses after the stop, or lost steps (bench T8). |
| Concurrency | The contract allows all 16 axes in one MOVE. Whether the clone can run them at once with independent starts and ramps is UNKNOWN (gate G4); if not, the ladder rejects what it cannot do. |
| Scan time and request servicing | Nothing. One request per scan, atomic block writes, and mid-scan memory updates are all UNKNOWN. The two-write form and the check word exist because of that. |
| Ethernet protocol, ports, unit id, D-to-register offset, connection count | Nothing. D numbers are transport-neutral. The contract needs three host connections (main, door, link worker) plus GX Works2 while commissioning (gate G5). The documents now give an address, 8 sockets and a socket model (section 9.1); the Modbus TCP port, how to enable it, and what the open programming-port sockets permit are not stated. |
| Retention | Nothing. The contract comes up safe whatever is retained (boot rules). Only BOOT_COUNT_LATCHED uses retention, and nothing depends on it. The maker's documents give classes (section 1 item 5; Flash, no battery, endurance not stated) and rule R7 forbids cyclic writes to retentive registers until bench T17; the conflict with the cyclic words is recorded in section 1 item 5. |
| Timer resolution and first-scan flag | The contract needs a first-scan pulse and an age resolution of 10 ms or better; whether the clone offers them is UNKNOWN (PRECEDENT: M8002 exists in another clone family's manual). |
| Input and output numbering, polarity, type | Nothing. X and Y numbering is octal on the silk (X0..X57, Y40..Y75). Home sensor type and polarity, and whether the output points sink or source, are bench facts (T3, T4, T11). |
| Aggregate and per-axis frequency caps | Nothing. The CAP words stay 0 until bench T5 to T7 measured them, and ARM is refused while they are 0. That holds for the canonical `ladder/head_v0.il.txt`. The best-estimate bench build carries guessed pulse-engine ceilings so that ARM can be exercised on the bench (section 7.2); they are not measurements and never go to the head. |

### 9.1 What the maker's documents now say about these items (DOC and CHAT, 2026-11-02; pointers, not a copy)

The full tables, page numbers and the one scope note are in **`docs/HARDWARE-FINDINGS.md` section 25** and are not repeated here; `docs/HEAD-PLC.md` section 10 is the working view. Nothing below was measured, connected, powered or sent, and no row passes a gate (`docs/HEAD-PLC.md` 1.3). A DOC or CHAT value is the expected value a bench test confirms or refutes.

| Item above | What the documents say, in short | Label | Where | What only the bench settles |
|---|---|---|---|---|
| Pulse pins and header | 16 channels: pulses `Y0` to `Y7` and `Y10` to `Y17`, direction `Y20` to `Y37`, pulse Yn paired with direction Y(n+0o20), one four-pin plug each, labels `DIR+ DIR- PUL- PUL+`, factory text "do not connect 24 V" | DOC | 25.2, 25.9 | the physical pin order and orientation, the differential level, the drive current (T4, meter only, no driver) |
| Per-channel block table | Flag and register bases per channel, **not monotonic** (`M8340`, `M8350`, `M8360`, `M8370`, `M8410`, `M8420`, `M8430`, `M8450`, then `M8470` to `M8500`, then `M8260` to `M8290`); never computed from the channel number. Inside a block: +0 BUSY monitor, +2 origin direction, +3 forward limit, +4 reverse limit, +5 to +7 logic inverts, +8 positioning driving, +9 pulse stop command; D side current value, base, maximum, creep and origin speed, and the two ramp times | DOC for `Y0` to `Y7`; **INFERRED** for `Y10` to `Y17` | 25.2, 25.3 | whether `Y10` to `Y17` blocks have the same layout and whether the instructions accept those outputs (T15, T16) |
| Ramp units | ms times, one acceleration and one deceleration register per channel; the manual's pages disagree on the order and the factory table is the basis | DOC | 25.3, 25.4 | the order, the span, the width and the range (T15, T5); the choice is section 7.1 |
| Aggregate and per-axis frequency caps | CHAT: first 8 axes 300 kHz, last 8 axes 200 kHz (which axes is INFERRED); silk 400K; diagram 500K; operands of ZRN, DRVI, DRVA and DVIT 10 to 200,000 Hz (32-bit), PLSV to 999,999 Hz (p.58). **Planning ceiling in this repository: 200 kHz per axis** (our own choice, not enforced by the board). 16 axes together at any rate, and any total or CPU limit: UNKNOWN | CHAT, DOC | 25.5 | the rate with all 16 channels pulsing (T6); the `CAP_*` words stay 0 until measured |
| Pulse behaviour at a stop | `M8029` is one flag for all channels and does **not** operate when a contact is switched OFF mid-move, which gives a decelerated stop; BUSY OFF does not mean stopped after PLSV; a limit flag in the direction of travel gives a decelerated stop and sets `M8329`; an operand change during a move is ignored; an edit in RUN that changes a positioning block decelerates the axis | DOC | 25.7 | what a stop does to the pulses and what happens when the PLC goes to STOP with a train running (T8) |
| Output state at STOP, power-up, fault, power loss | the manual is silent. CHAT "same as Mitsubishi" names no state; it is an expected value to confirm or refute, not a fact; a later UNATTRIBUTED text adds conflicting per-event claims (HARDWARE-FINDINGS 25.14), also to confirm or refute | CHAT; UNATTRIBUTED | 25.11 item 2, 25.14 | the line states at every one of those events (T3) |
| Input and output numbering, polarity, type | General outputs `Y40` to `Y75` (silk) are NPN open collector, "24V 3A" with the unit of 3 A unstated; inputs `X0` to `X57` are NPN with one common; the fast DOG inputs of ZRN are `X0`, `X1`, `X4`, `X5`, any other DOG input is handled in the scan | DOC, CHAT | 25.9, 25.7 | which common level makes an input read ON, the per-point current, and the polarity of each sensor (T1B, T11) |
| Ethernet protocol, ports, connection count | Default `192.168.0.150/24`, router `192.168.0.1`; 8 sockets; sockets 4 and 5 open (TCP, ports 5556 and 5551, programming-port protocol); sockets 6 and 7 open (UDP, ports 5558 and 5559); sockets 0 to 3 closed; Modbus TCP exists only as socket mode 3 and its **port is not stated**; frames are served once per scan; **no authentication is described** and `Y` and the special registers are writable over Modbus | DOC | 25.8 | how Modbus TCP is enabled, on which port, how many connections really work, what the programming-port protocol permits (T9, T1) |
| Retention | Flash, no battery; `D200` to `D7999` and `R0` to `R32767` retentive (software-settable); `D0` to `D199` and `M0` to `M499` "supports retention", ambiguous; write timing and endurance not stated | DOC | 25.10 | which ranges survive a power cycle and how a write behaves (T17); rule R7 until then |
| Keyword | no keyword at the factory (CHAT); the strongest kinds are released only by a full memory clear (DOC); **rule R6: never set one**, and the factory super-password string is written nowhere in this repository | DOC, CHAT | 25.10 | whether a keyword is already set on the unit (watch whether a connect asks for one) |

**Hazards a motion body and any future HOME must respect (DOC, `docs/HARDWARE-FINDINGS.md` section 25.7; none is tested on this unit).**

- **Limit flags.** The forward and reverse limit flags of a channel are program bits. The ladder must copy a sensor into the flag itself, and the flag then gives a **decelerated** stop (immediate for PLSV without ramps) and sets `M8329`. That is a program interlock in an uncertified device, not a travel limit, and the Z limit words of the contract stay a host-side duplicate.
- **ZRN.** It stops from creep speed **without deceleration**, so the creep speed must be low and the stop point moves with it. Only `X0`, `X1`, `X4` and `X5` are fast DOG inputs; any other DOG input is handled in the scan, which makes fast homing of eight Z home sensors scan dependent. The ZRN mode digit and offset registers are not documented for `Y10` to `Y17`, so no ZRN offset is used on them. HOME stays RESERVED.
- **PLSV.** It has no pulse count. Never change the sign of the frequency while pulsing: set it to zero, wait for the stop, then change the sign. **BUSY going OFF does not mean the axis has stopped.** The manual's own words for a sign change under way include damage to the machinery.
- **`M8029` is one flag for all channels,** and it does not operate when a contact is switched OFF mid-move. A body for 16 axes uses the per-channel BUSY flag and a timeout, never `M8029`. While a channel's BUSY is ON, no positioning instruction naming that output can start, even with its contact OFF.
- **Operand changes during a move are ignored,** and an edit made in RUN that changes a positioning block decelerates that axis to a stop. No in-RUN edit while an axis moves.

## 10. What the contract does assume (each one must be proven on the bench)

| Id | Assumption |
|---|---|
| A1 | D100 to D399 exist as 16-bit words that the ladder and the Ethernet side can both read and write (bench T1, T9). |
| A2 | The ladder has move, add, subtract, compare, bit logic, and either indirect addressing or enough room to unroll loops over 16 axes. 32-bit moves keep the low word first. |
| A3 | A first-scan flag exists (PRECEDENT: M8002 in another clone family's manual). |
| A4 | A 16-bit add wraps modulo 65536 without error. |
| A5 | A write confirmed by its response is visible to the ladder no later than the next scan, and writes of one connection are applied in the order they were confirmed. |
| A6 | At least three simultaneous host connections are served (main, stop door, link worker). |

**Status for this board, unchanged: A1 to A6 are all UNKNOWN until the bench proves them. None is flipped to confirmed by anything below.**

### 10.1 Family evidence from one third-party tree (V8.8 only; a note, not a rule change)

On 2026-11-02 a third-party open firmware tree for a different board (the Chuanrenji FX3U-IE family, version V8.8: STM32F103, 21 inputs, 16 outputs, two pulse channels) was read, read-only. It is a reference for what ONE FX3U-style interpreter does. Nothing was run, flashed or sent to any device. Its image and pin map are REFUTED as this board's firmware (`docs/HARDWARE-FINDINGS.md` section 24); whether the clone is a derivative of the same code is UNKNOWN, leaning no. So every row below holds for that tree only and says nothing about the clone. Paths are inside the tree's `FX3U-IE-V8.8/` folder (third-party, not in this repo; cited by path:line and paraphrased, never copied). Tags: SOURCE (line re-read), INFERRED (reasoned from the lines, not run).

| Id | What the V8.8 tree shows (V8.8 only) | Tag |
|---|---|---|
| A1 | Holding register 4096 + n is the array element the interpreter uses for D n (D200 sits at element 0x1000 + 200), and a read copies elements out directly (`users/PLC_CONF.H:652-653`, `MOD/modbus_slave.c:832-836`, `users/PLC_Dialogue.h:97`). | SOURCE |
| A2 | MOV, DMOV, ADD, SUB, INC, word logic, compare contacts and the V and Z index registers exist (`users/ladder.c:1678-1697`, `2690`, `2786`, `2914-2922`, `3394-3402`, `4423-4456`, `745`, `795-803`). A 32-bit store is a native 32-bit write at the D address, so the low word lands first. | SOURCE for the instructions; INFERRED for the word order (little-endian MCU, `users/PLC_Dialogue.h:143`) |
| A3 | The first-scan relay M8002 is ON for the first scan after power-up and again for the first scan after every STOP to RUN, because the stop path clears its "has scanned" flag (`users/ladder.c:6213`, `6339-6343`, `6557-6558`). | SOURCE |
| A4 | A 16-bit ADD forms the sum in a 32-bit temporary and the D destination takes the low 16 bits, with no overflow handling in those lines (`users/ladder.c:2918`, `933`). | SOURCE (the wrap itself was not run) |
| A5 | The main loop runs one scan, then one socket's frame, then the next pass (`users/main.c:190-272`). So a Modbus request is likely served between scans and not inside one. | INFERRED (static order of calls; interrupt handlers that write other regions were not excluded; **FC16 atomicity with respect to the scan is INFERRED, never proven**) |
| A6 | Eight W5500 sockets are each opened as a listener on one port and serviced one per loop pass (`Ethernet/W5500/types.h:6`, `Ethernet/Internet/tcp_demo.c:115-156`). No keep-alive is armed (`users/main.c:159-160`, commented out). | SOURCE for the loop; INFERRED for how many clients the chip really accepts |

### 10.2 If the clone clears low D registers on STOP (hypothesis; no rule changes)

In the V8.8 tree a STOP clears D0 to D199 and D601 to D7999 and M0 to M511, once on entry for the switch and on every pass while the program is soft-stopped, and leaves D200 to D600 in RAM (`users/PLC_Other.C:298-325`, `users/PLC_Dialogue.h:73-98`, `users/ladder.c:6570-6597`; SOURCE, V8.8 only). Nothing says the clone does this. If it does, then:

- STATUS (D100-D123), CONFIG (D144-D158) and MAILBOX (D160-D167) all read zero after any STOP, and a host write into them while the program is soft-stopped is erased on the next pass. A zero `IF_MAGIC` already makes the host refuse to go on (H1).
- The host therefore treats an **all-zero STATUS, a `BOOT_COUNT` change or a check-word mismatch as "config lost"**, and writes CONFIG again, then ARMs, in the order H11 already gives. It never pre-loads CONFIG while the PLC is stopped and never claims a "last known state" across a STOP. H9 (restart detection) and H11 (reset) already cover restart and re-arm; this adds no rule and changes no word, offset, code or the layout id 0x0195.
- `BOOT_COUNT_LATCHED` (D200 in head_v0) is written by an `INC` on the first-scan relay. On a family where that relay pulses on every STOP to RUN (A3 above), the word counts **run-starts**, not power-ups. That matches the contract's own text, where a STOP-to-RUN is a boot (section 5.3). It also means the word is only useful as a restart signal, never as a power-cycle count, and it may fall back to 1 after a power loss if D200 is not retained (retention across power loss needs FRAM and a power-fail save in that tree, `users/PLC_CONF.H:22`, `MOD/bsp_timer.c:287-323`; UNKNOWN on the clone).
- The head_v0 private words D400 to D599 sit inside the range that tree keeps across STOP (D200-D600), and its private M devices (all at or below M499) sit inside the range it wipes. This is noted for the bench only; head_v0 is not changed.

### 10.3 A1 to A6 against the maker's documents (2026-11-02; every status unchanged)

The documents give claims on paper (`docs/HARDWARE-FINDINGS.md` section 25). They do not prove an assumption, and **A1 to A6 stay UNKNOWN until the bench proves them.** What each document says, and what it leaves out:

| Id | What the documents say (DOC) | Label | Still not stated |
|---|---|---|---|
| A1 | The serial Modbus table maps `D0` to `D7999` from holding address 0x0000 and `D8000` to `D8511` from 0x1F40 (p.83), so holding address n for `Dn` is the documented serial mapping, not the V8.8 `4096 + n`. | DOC for serial; INFERRED for TCP | whether the same table holds over Modbus TCP, the TCP port, the unit id, and how Modbus TCP is enabled (an option word, written by the owner only, R8) |
| A2 | Section 25.6 lists the positioning, high-speed, Modbus and socket instructions only. | UNKNOWN | the move, add, subtract, compare and indirect-addressing instructions, and 32-bit word order |
| A3 | Not addressed by section 25. | UNKNOWN (PRECEDENT unchanged) | whether `M8002` exists and when it is ON |
| A4 | Not addressed by section 25. | UNKNOWN | the 16-bit wrap |
| A5 | Ethernet frames are processed once per user-program scan, so the speed depends on the scan time (p.108). | DOC | whether a block write is atomic against the scan, the order of writes from one connection, and the scan time with 16 axes pulsing |
| A6 | 8 sockets, "the same IP and the same port count as one connection", at most 8 stations (p.108); sockets 0 to 3 ship closed. | DOC | the wording is ambiguous for three host connections from one host address to one port (counted as one, or refused?), and whether GX Works2 takes a slot. The contract needs main, door and link worker plus GX Works2 |

## 11. Residuals (restated, not softened) and change rules

This file touches a safety-relevant path: stop, watchdog, valves. It adds **no safety function**. The register contract narrows what a software fault can do; it does not make the head safe.

- ⚠ The E-stop is single-channel and **needs a person**. Nothing stops this machine automatically except software that may itself have failed. No external device monitoring, no guard interlock, no controller-enforced travel limit (the Z limit words are a host-side duplicate), `UnverifiedRotationFeedback` is active (it concerns the R axes whose motors were just swapped).
- ⚠ Standing entries: Y1/Y2 racking undetected; the vendor boards acknowledge nothing (a PLC acknowledgement counts only after bench proof for the head leg); Z height is a belief.
- ⚠ The head leg of every software stop reaches **no device today**. What the E-stop removes on the head (driver supply, valve supply, pump, a held part) is unrecorded. Output state at STOP is unknown. The burn cause is unknown.
- ⚠ The PLC is an uncertified device with opaque firmware and unknown retention. Its Ethernet writes are unauthenticated: keep the head NIC isolated permanently. The maker's documents add no protection: they describe none, they list `Y` and the special registers as writable over Modbus, and two TCP sockets and two UDP sockets are open by default with a protocol whose permissions are not stated (`docs/HARDWARE-FINDINGS.md` section 25.8). The default address `192.168.0.150` lies inside the ZMC subnet.
- ⚠ The PLC's forward and reverse limit flags are program bits, not enforced limits (section 8 item 5). No controller or drive enforces a travel limit on any axis of this machine.
- ⚠ The hold-or-drop decision (section 5.4) and the stop and E-stop arrangement for the head are open owner decisions. Whether a Z carriage holds or falls when its driver loses power is UNKNOWN, and Z is open loop.
- ⚠ DOC and CHAT evidence passes no gate. This file contains no row tagged MEASURED.
- ⚠ A best-estimate value (section 7.2) passes no gate either.
- ⚠ A stop must reach three controllers (the ZMC, the gantry board, this PLC) over three links. `smt-contract`'s arm gate and admission check are per command, not per link, and nothing models "accepted by two of three". That gap is open and this contract does not close it.

**Change rules.** A change that adds, moves, renumbers or reinterprets a word, bit, opcode or code: edit `regmap.json`, run `python3 -I host/regmap_check.py`, put the printed value of `python3 -I host/regmap_check.py --print-layout-id` into `contract.layout_id`, bump `contract.version` if the change is not backward compatible, and regenerate the tables here. A hardware-facing change (valve policy, STOP behaviour, limits) is logged in `docs/SAFETY-RESIDUALS.md` first, then `docs/HARDWARE-FINDINGS.md`, as the standing rule requires.

## 12. Pending decisions

| Item | Status |
|---|---|
| Valve policy on a stop (hold or drop) | **PENDING OWNER DECISION.** Default hold. Section 5.4. |
| Blocking or queued host writes (`docs/HEAD-PLC.md` 4.5, gate G6) | **DECIDED by the owner, 2026-11-02 12:10 UTC: queued.** Commands go through a link worker's queue and their results arrive separately; the stop never enters the queue and uses its own pre-opened connection (H12, H14, H15). G6 stays NOT PASSED until the bench proof and T13. |
| Blow and purge valves, upper lamp, driver enable lines | Not in v1. Open: which output a purge would use on an 8-coil head is unrecorded. |
| Z up-moves while the count is unknown | PROPOSAL, mirrors the host (`webui-server.ps1:6588-6596`). Confirm at bench G8. |
| Ceilings (CAP words) and the real speed and accel limits | Blocked until bench T5 to T7. ARM is refused while a CAP is 0. The best-estimate bench build has guessed pulse-engine ceilings (section 7.2), for the bench only. |
| HOME | RESERVED. Blocked until the seller's manual and the bench results. |
| Transport binding (Modbus TCP, MC 1E, MC 3E) | Blocked until the seller proves one. The documents name Modbus TCP only as a socket mode with no port (section 9.1); enabling it is an owner action at the bench (R8). |
| Ramp conversion (ACCEL in pulses/s^2 to the maker's ms time) | **Not decided for the head.** Four options in section 7.1. Option A is written for the best-estimate bench build (section 7.2) so that the bench can test it; choosing it for the head waits for bench T5, T15 and T7. |
| Host rule for the millisecond window | **Written for the bench driver only** (`tools/plc_bench.py`, 2026-11-02): it reads the window from the pin tables through `gen_axis_blocks.apply_guess` and refuses a move outside it unless the command says `--outside-window`. `host/plc_link.py` has no rule; a server-side host driving the best-estimate build must keep inside the window of section 7.2 or take a latched PULSE_ENGINE stop. `host/mock_plc.py` models the build's refusal with `body="guess_ms"`. |
| Cyclic writes against rule R7 | **Open conflict.** Section 1 item 5. Waits for bench T17. No word moves before then. |
| Which header carries which axis | PROPOSAL in `ladder/axis_pins.json` (axis a on channel a). A wiring decision of the owner, never taken from a manual example. |
| Moves on axes 4 and 6 (channels Y4 and Y6) through the best-estimate build | **Refused by the bench driver** (added 2026-11-02, review): a move of those channels writes words inside the span rule R8 keeps untouched (`D8410` to `D8419`, `M8438`, `D8438`; §25.4 gives `D8410` to `D8416`, `M8438` and `D8438` to COM2, `D8419` scope unstated). Waits for hamed to resolve the COM2 collision (T15-14) and change R8 (section 7.2). The build itself does not refuse such a move. |
