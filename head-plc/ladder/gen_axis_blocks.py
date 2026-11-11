#!/usr/bin/env python3
"""gen_axis_blocks.py: generator for module B (the clone-dependent pulse blocks) of head_v0.il.txt.

STATUS: PROPOSAL tooling, 2026-11-01. The clone PLC is DECIDED, NOT FITTED, NOT POWERED. Nothing this script emits has been
compiled in GX Works2 or run on the clone or on any PLC. Every instruction it can emit (DPLSY, DDRVI) is an FX3U name taken
from the engineer's knowledge and is UNVERIFIED for the clone; every pin, busy flag and ramp register comes from
axis_pins.json. Since 2026-11-02 its pul, dir and busy_flag values are filled from DOC evidence (the maker's F3U manual and
factory channel table; DOC for Y0 to Y7, the Y10 to Y17 busy flags INFERRED; none of it MEASURED). The bench facts stay null
(family, start timeout, DIR polarity, ramp register and unit), and those nulls are what makes this script refuse today.
CLONE-DEPENDENT: the whole output.
Outputs at STOP, power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone, and the valve policy of the
ladder cannot override a hardware default. The output of this script is not a safety function.

What it does
  Reads axis_pins.json and regmap.json, and REFUSES to emit anything (exit code 2, nothing on stdout, nothing written)
  while the instruction family, the start timeout, or any required pin, polarity, busy flag or ramp register is null or
  invalid, or while two axes would share an output. Otherwise it prints module B as instruction list, or splices it
  between the ';@B_INSERT_BEGIN' and ';@B_INSERT_END' markers of a copy of head_v0.il.txt.
  It never writes axis_pins.json and refuses an --out that names the pins file, the regmap or the splice source.
  --out is created exclusively: a file that already exists is never overwritten (exit code 2, the old file untouched).
  That covers head_v0.il.txt, head_v0.ladder.txt, DEVICES.md and any earlier output, not only the named inputs.

Families (both UNVERIFIED on the clone)
  PLSY  fixed-rate test blocks: one DPLSY per axis at the SPEED of the move, DIR driven by this ladder. ACCEL is NOT HONOURED.
        This deviates from INTERFACE section 7 and is for bench measurement only (it exists to measure maximum speed and
        counts, bench T5 to T7). Do not run production on it.
  DRVI  relative moves: one DDRVI per axis. DDRVI drives the DIR output itself with the FX3U convention (ON = positive), so
        dir_positive_on must be true. Two ramp units:
        ramp_reg_unit "pulses_per_s2": the ramp register is written with the contract ACCEL as it is (a clone whose ramp
          register takes pulses/s^2; not this clone).
        ramp_reg_unit "ms" (added 2026-11-02, INTERFACE section 7.2): the clone's ramp registers are TIMES in ms (DOC). For
          each move the body computes t = ceil(1000 x SPEED / ACCEL) ms with DMUL and DDIV, writes t to both ramp registers
          of the channel block (+8 and +9), writes SPEED to the block's maximum-speed register (+3, 32 bit) and 0 to its base
          speed (+2), so the ramp spans 0 to SPEED whichever of the two readings of INTERFACE 7.1 the clone follows. The
          realised acceleration 1000 x SPEED / t is never above ACCEL. A move the instruction cannot take (SPEED, |DELTA|,
          ACCEL or t outside the table's ranges) or whose registers do not read back the written value is NOT STARTED and
          reported as PFAULT (PULSE_ENGINE), with a reason code in D1100+a. Optional: the table's ramp_enable_flag is held
          ON every scan, and abort_stop_flag sets the block's +9 pulse stop command on an abort.
  Both families, both units (added 2026-11-02, review finding): a request that finds the channel's busy flag already ON in
  its request scan is NOT STARTED and reported as PFAULT (PULSE_ENGINE); on the ms path the reason word gets 4 (REASON_BUSY).
  Opening the drive contact is a decelerated stop (DOC), so after an abort the earlier train can still be running when the
  next request arrives, and no positioning instruction starts on a channel whose busy flag is ON (DOC). Without this refusal
  the old train's busy flag would be taken as the new move's start and its end reported as FIN. For the same reason the
  pulse-seen latch is never set in the request scan, where the drive rung is OFF.

Best-estimate build (--guess FILE, added 2026-11-02 on the owner's instruction)
  axis_pins.json keeps its bench facts null and the generator keeps refusing it alone. --guess names a separate file
  (axis_pins.guess.json) whose values fill ONLY the fields that axis_pins.json leaves null; a value axis_pins.json already
  has always wins. Every filled field is listed in a banner at the top of the output and of module B, and an --out for a
  build that carries a guess must have ".guess." in its file name. With --splice-into, the four ;@CAP_* lines of the copy
  get the guess file's ceilings, but only where the line still holds K0 (a ceiling someone already typed is kept).
  A best-estimate build is for the bench only: nothing in it is MEASURED, and fitting the PLC to the head stays NO-GO
  until the gates of docs/HEAD-PLC.md pass.

Run:  python3 -I gen_axis_blocks.py [--pins axis_pins.json] [--regmap ../regmap.json] [--guess axis_pins.guess.json]
                                    [--out FILE] [--splice-into head_v0.il.txt --out NEW_FILE]
Standard library only.
"""
import argparse
import copy
import hashlib
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_PINS = os.path.join(HERE, "axis_pins.json")
DEFAULT_REGMAP = os.path.normpath(os.path.join(HERE, os.pardir, "regmap.json"))

# Interface of module B (DEVICES.md section 3). Repeated here on purpose; test_gen_axis_blocks.py runs the output
# against the real module A text, so a drift between the two shows up as a failing scenario.
M_BODY, M_FC = 46, 47
M_SEEN = 240            # M240+a  B private: a pulse-busy flag was seen for this move
M_AX = 304              # M304+8a BUSY (+0)
M_REQ, M_ABORT, M_FIN, M_PFAULT = 432, 448, 464, 480
D_BDELTA, D_BSPEED, D_BACCEL = 860, 900, 940
D_PCOUNT = 1000         # D1000+2a  pulse count handed to the instruction (32 bit)
D_PSPEED = 1032         # D1032+2a  speed handed to the instruction (32 bit)
T_BASE = 201            # T201+a    start timeout (10 ms unit in the FX3U class)
PRIVATE_M_MAX = 499     # M0-M499 belong to module A and B
FAMILIES = ("PLSY", "DRVI")
RAMP_UNITS = ("pulses_per_s2", "ms")
EXPECTED_AXES = 16
# ms ramp path only (B private, DEVICES.md section 3; cleared by module A's first-scan ZRST D400 D1199)
D_PROD = 1064           # D1064-D1067  DMUL product 1000 x SPEED (64 bit; the low 32 bits are used), shared scratch
D_QUOT = 1068           # D1068-D1071  DDIV quotient (t, 32 bit) and remainder, shared scratch
D_TLAST = 1072          # D1072+a      last ramp time written for axis a, ms (for the GX Works2 monitor)
D_REASON = 1100         # D1100+a      why axis a's last request was not started: 0 none, 1 range, 2 read-back, 3 start timeout,
                        #              4 channel busy flag already ON in the request scan
REASON_RANGE, REASON_READBACK, REASON_TIMEOUT = 1, 2, 3
REASON_BUSY = 4         # the channel's busy flag is ON in the request scan (an earlier train still running): not started
SPECIAL_D_LO, SPECIAL_D_HI = 8000, 8511     # the special D range of the manual's Modbus map (p.83)
SPECIAL_M_LO, SPECIAL_M_HI = 8000, 8511
MS_LIMITS = (("ramp_time_ms_min", 1, 32767), ("ramp_time_ms_max", 1, 32767),
             ("speed_hz_min", 1, 2 ** 31 - 1), ("speed_hz_max", 1, 2 ** 31 - 1), ("count_abs_max", 1, 2 ** 31 - 1))

_Y = re.compile(r"^Y[0-7]{1,3}$")
_M = re.compile(r"^M(\d{1,4})$")
_D = re.compile(r"^D(\d{1,4})$")


class Refusal(Exception):
    def __init__(self, problems):
        Exception.__init__(self, "; ".join(problems[:3]))
        self.problems = problems


def load_json(path):
    with open(path, "rb") as f:
        raw = f.read()
    return json.loads(raw.decode("utf-8")), hashlib.sha256(raw).hexdigest()


def regmap_axes(regmap):
    """(layout_id, [axis names]) from regmap.json; raises Refusal if the contract is not what this generator knows."""
    try:
        layout = regmap["contract"]["layout_id"]
        arrs = {a["name"]: a for a in regmap["arrays"]}
        names = list(arrs["AX_CMD"]["index_names"])
        count = arrs["AX_CMD"]["count"]
    except (KeyError, TypeError) as e:
        raise Refusal(["regmap.json does not have the expected structure (%r)" % (e,)])
    if count != EXPECTED_AXES or len(names) != EXPECTED_AXES:
        raise Refusal(["regmap.json has %d axes; this generator is written for %d" % (count, EXPECTED_AXES)])
    return layout, names


def accel_ceiling(pins):
    """The largest ACCEL the ms path can ever realise: t = 1000 x SPEED / ACCEL must be at least ramp_time_ms_min at
    SPEED = speed_hz_max, so ACCEL <= 1000 x speed_hz_max / ramp_time_ms_min (rounded down). Any ACCEL above it is refused."""
    return (1000 * pins["speed_hz_max"]) // pins["ramp_time_ms_min"]


def _check_ms_axis(tag, name, ax, busy_n, ramp_flag, used_block):
    """Problems of one axis for the ms ramp path: d_block (the D side of the channel block) and ramp_reg (its +8 word)."""
    problems = []
    db = ax.get("d_block")
    if db is None:
        problems.append("NULL %s.d_block: the D side of the channel block of %s is unknown" % (tag, name))
        n = None
    else:
        m = _D.match(db) if isinstance(db, str) else None
        n = int(m.group(1)) if m else None
        if n is None:
            problems.append("%s.d_block %r is not a D device" % (tag, db))
        elif not SPECIAL_D_LO <= n <= SPECIAL_D_HI - 9:
            problems.append("%s.d_block %s: the whole block D%d-D%d must lie inside the special registers D8000-D8511" % (tag, db, n, n + 9))
            n = None
        elif busy_n is not None and n != busy_n:
            problems.append("%s.d_block %s does not carry the digits of busy_flag M%d: the factory table gives the M and D bases "
                            "of a channel with the same digits" % (tag, db, busy_n))
            n = None
        else:
            for k in range(n, n + 10):
                if k in used_block:
                    problems.append("%s.d_block %s overlaps the block of %s" % (tag, db, used_block[k]))
                    n = None
                    break
            else:
                for k in range(n, n + 10):
                    used_block[k] = tag
    if ramp_flag is not None and busy_n is not None and busy_n <= ramp_flag <= busy_n + 9:
        problems.append("%s: ramp_enable_flag M%d lies inside the flag block M%d-M%d of %s" % (tag, ramp_flag, busy_n, busy_n + 9, name))
    rr = ax.get("ramp_reg")
    if rr is None:
        problems.append("NULL %s.ramp_reg: no acceleration-time register for %s" % (tag, name))
    elif n is not None and rr != "D%d" % (n + 8):
        problems.append("%s.ramp_reg %r must be D%d, the acceleration-time word at offset +8 of d_block %s (DEVICES.md 8.1)" % (tag, rr, n + 8, db))
    return problems


def check_table(pins, regmap):
    """Every reason the table cannot be used, as a list of strings. Empty list = usable."""
    problems = []
    try:
        layout, names = regmap_axes(regmap)
    except Refusal as r:
        return list(r.problems)
    if not isinstance(pins, dict):
        return ["axis_pins.json is not an object"]
    if pins.get("layout_id") != layout:
        problems.append("layout_id is %r but regmap.json says %r: the table was written for another contract" % (pins.get("layout_id"), layout))

    family = pins.get("family")
    if family is None:
        problems.append("NULL family (PLSY or DRVI): the pulse instruction family of the clone is unknown")
    elif family not in FAMILIES:
        problems.append("family %r is not one of %s" % (family, "/".join(FAMILIES)))

    t = pins.get("start_timeout_ms")
    if t is None:
        problems.append("NULL start_timeout_ms: no measured start timeout")
    elif isinstance(t, bool) or not isinstance(t, int) or t < 10 or t > 32760 or t % 10:
        problems.append("start_timeout_ms %r must be an integer multiple of 10 between 10 and 32760" % (t,))

    unit = pins.get("ramp_reg_unit") if family == "DRVI" else None
    ms = family == "DRVI" and unit == "ms"
    if family == "DRVI":
        if unit is None:
            problems.append("NULL ramp_reg_unit: the unit of the clone's ramp register is unknown")
        elif unit not in RAMP_UNITS:
            problems.append("ramp_reg_unit %r: REFUSED, no conversion from the contract ACCEL (pulses/s^2) to that unit is implemented "
                            "(only %s), and INTERFACE section 7 says to reject what cannot be realised, never to substitute"
                            % (unit, " and ".join(repr(x) for x in RAMP_UNITS)))
    lim = {}
    ramp_flag = None
    if ms:
        for key, lo, hi in MS_LIMITS:
            v = pins.get(key)
            if v is None:
                problems.append("NULL %s: the ms ramp path needs it (INTERFACE section 7.2)" % key)
            elif isinstance(v, bool) or not isinstance(v, int) or v < lo or v > hi:
                problems.append("%s %r must be an integer from %d to %d" % (key, v, lo, hi))
            else:
                lim[key] = v
        if len(lim) == len(MS_LIMITS):
            if lim["ramp_time_ms_min"] > lim["ramp_time_ms_max"]:
                problems.append("ramp_time_ms_min %d is above ramp_time_ms_max %d" % (lim["ramp_time_ms_min"], lim["ramp_time_ms_max"]))
            if lim["speed_hz_min"] > lim["speed_hz_max"]:
                problems.append("speed_hz_min %d is above speed_hz_max %d" % (lim["speed_hz_min"], lim["speed_hz_max"]))
            amax = accel_ceiling(pins)
            if amax < 1:
                problems.append("speed_hz_max and ramp_time_ms_min leave no realisable ACCEL")
            if 1000 * lim["speed_hz_max"] + amax >= 2 ** 31:
                problems.append("1000 x speed_hz_max + the largest realisable ACCEL (%d) does not fit in 31 bits: the ladder computes "
                                "1000 x SPEED + ACCEL - 1 in a signed 32-bit word" % amax)
        rf = pins.get("ramp_enable_flag")
        if rf is None:
            problems.append("NULL ramp_enable_flag: an M special such as \"M8338\" to hold ON, or false for none")
        elif rf is not False:
            m = _M.match(rf) if isinstance(rf, str) else None
            if not m or not SPECIAL_M_LO <= int(m.group(1)) <= SPECIAL_M_HI or int(m.group(1)) in (8000, 8002):
                problems.append("ramp_enable_flag %r must be false or an M special from M8000 to M8511 other than M8000 and M8002" % (rf,))
            else:
                ramp_flag = int(m.group(1))
        sf = pins.get("abort_stop_flag")
        if sf is None:
            problems.append("NULL abort_stop_flag: true to set the block's +9 pulse stop command on an abort, or false")
        elif not isinstance(sf, bool):
            problems.append("abort_stop_flag %r is not true or false" % (sf,))

    reserved = pins.get("reserved_outputs")
    if not isinstance(reserved, list) or not reserved or not all(isinstance(x, str) and _Y.match(x) for x in reserved):
        problems.append("reserved_outputs must list the valve outputs (Y40-Y47) and is missing or malformed")
        reserved = []

    axes = pins.get("axes")
    if not isinstance(axes, list) or len(axes) != EXPECTED_AXES:
        problems.append("axes must be a list of %d entries" % EXPECTED_AXES)
        return problems

    used_pins, used_busy, used_ramp, used_block = {}, {}, {}, {}
    for a, ax in enumerate(axes):
        tag = "axes[%d]" % a
        if not isinstance(ax, dict):
            problems.append("%s is not an object" % tag)
            continue
        if ax.get("index") != a or ax.get("name") != names[a]:
            problems.append("%s is %r/%r but regmap.json says axis %d is %s" % (tag, ax.get("index"), ax.get("name"), a, names[a]))
        for key in ("pul", "dir"):
            v = ax.get(key)
            if v is None:
                problems.append("NULL %s.%s: output point of %s %s is unknown" % (tag, key, names[a], key.upper()))
            elif not isinstance(v, str) or not _Y.match(v):
                problems.append("%s.%s %r is not an octal Y point such as Y2" % (tag, key, v))
            elif v in reserved:
                problems.append("%s.%s %s is a reserved valve output" % (tag, key, v))
            elif v in used_pins:
                problems.append("%s.%s %s is already used by %s: two axes would share an output" % (tag, key, v, used_pins[v]))
            else:
                used_pins[v] = "%s.%s" % (tag, key)
        pol = ax.get("dir_positive_on")
        if pol is None:
            problems.append("NULL %s.dir_positive_on: DIR polarity of %s is unknown (a wrong guess drives the nozzle the other way)" % (tag, names[a]))
        elif not isinstance(pol, bool):
            problems.append("%s.dir_positive_on %r is not true or false" % (tag, pol))
        elif family == "DRVI" and pol is False:
            problems.append("%s.dir_positive_on is false but DDRVI drives DIR ON for positive; no inversion is generated" % tag)
        bf = ax.get("busy_flag")
        busy_n = None
        if bf is None:
            problems.append("NULL %s.busy_flag: no pulse-busy flag for %s" % (tag, names[a]))
        else:
            m = _M.match(bf) if isinstance(bf, str) else None
            if not m:
                problems.append("%s.busy_flag %r is not an M device" % (tag, bf))
            else:
                n = int(m.group(1))
                if n <= PRIVATE_M_MAX or n in (8000, 8002):
                    problems.append("%s.busy_flag %s collides with the M0-M499 range of modules A and B or with M8000/M8002" % (tag, bf))
                elif bf in used_busy:
                    problems.append("%s.busy_flag %s is already used by %s: completion would be ambiguous" % (tag, bf, used_busy[bf]))
                else:
                    used_busy[bf] = tag
                    busy_n = n
        if ms:
            problems.extend(_check_ms_axis(tag, names[a], ax, busy_n, ramp_flag, used_block))
        elif family == "DRVI":
            rr = ax.get("ramp_reg")
            if rr is None:
                problems.append("NULL %s.ramp_reg: no ramp register for %s" % (tag, names[a]))
            else:
                m = _D.match(rr) if isinstance(rr, str) else None
                if not m:
                    problems.append("%s.ramp_reg %r is not a D device" % (tag, rr))
                else:
                    n = int(m.group(1))
                    if n + 1 >= 100 and n < D_PSPEED + 32:
                        problems.append("%s.ramp_reg %s overlaps D100-D1063, the contract words and private words of modules A and B" % (tag, rr))
                    elif n + 1 >= SPECIAL_D_LO and n <= SPECIAL_D_HI:
                        problems.append("%s.ramp_reg %s lies in the special registers D8000-D8511: on this clone those are channel-block "
                                        "words such as the millisecond ramp times, not a pulses/s^2 register (axis_pins.json _source)" % (tag, rr))
                    else:
                        for k in (n, n + 1):
                            if k in used_ramp:
                                problems.append("%s.ramp_reg %s overlaps the 32-bit ramp register of %s" % (tag, rr, used_ramp[k]))
                                break
                        else:
                            used_ramp[n] = used_ramp[n + 1] = tag
    return problems


# ------------------------------------------------------------------------------------------------ emitter
def emit(pins, regmap, pins_sha="", banner=None):
    """Module B as instruction list text. Raises Refusal when the table is unusable. Pure: reads nothing, writes nothing.
    banner: comment lines (each starting with ';') placed first, used by a best-estimate build to list its guesses."""
    problems = check_table(pins, regmap)
    if problems:
        raise Refusal(problems)
    layout, names = regmap_axes(regmap)
    family = pins["family"]
    ms = family == "DRVI" and pins.get("ramp_reg_unit") == "ms"
    tmo = pins["start_timeout_ms"] // 10
    out, n = [], [0]

    def rung(title, instrs):
        n[0] += 1
        out.append("; B%04d [S4] %s" % (n[0], title))
        out.extend(instrs)
        out.append("")

    if banner:
        out.extend(banner)
    out.append("; ----------------------------------------------------------------------------------------------")
    out.append("; MODULE B, GENERATED by gen_axis_blocks.py. Do not edit by hand; change axis_pins.json and regenerate.")
    out.append("; family: %s   layout id: 0x%04X   axis_pins.json sha256: %s" % (family, layout, pins_sha or "(not given)"))
    out.append("; STATUS: NOT compiled in GX Works2 and NOT run on the clone or on any PLC. CLONE-DEPENDENT: every instruction,")
    if banner:
        out.append(";   pin, busy flag and ramp register below comes from axis_pins.json with its nulls filled from axis_pins.guess.json")
        out.append(";   (GUESS, DOC or INFERRED as the banner above lists; never MEASURED).")
    else:
        out.append(";   pin, busy flag and ramp register below comes from the table, whose values are facts of the clone board.")
    out.append("; Outputs at STOP, power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone. The valve policy of")
    out.append(";   module A cannot override a hardware default. This block is not a safety function; the E-stop needs a person.")
    out.append("; Interface (DEVICES.md section 3): in M%d+a REQ, M%d+a ABORT, D%d+2a DELTA, D%d+2a SPEED, D%d+2a ACCEL;" % (M_REQ, M_ABORT, D_BDELTA, D_BSPEED, D_BACCEL))
    out.append(";   out M%d+8a BUSY, M%d+a FIN, M%d+a PFAULT, M%d BODY, M%d FAULT_CONDITION. Private: M%d+a, D%d-D%d, T%d-T%d." % (
        M_AX, M_FIN, M_PFAULT, M_BODY, M_FC, M_SEEN, D_PCOUNT, D_PSPEED + 31, T_BASE, T_BASE + 15))
    if family == "PLSY":
        out.append("; PLSY = FIXED-RATE TEST BODY. ACCEL is NOT honoured: every move runs at constant SPEED. This deviates from INTERFACE")
        out.append(";   section 7 and is for bench measurement only. Do not use it for production.")
    elif not ms:
        out.append("; DRVI: ACCEL is written to the clone's ramp register unconverted (the table states that register takes pulses/s^2).")
    if not ms:
        out.append("; A request while the channel's busy flag is still ON (an earlier train still running, for example decelerating after")
        out.append(";   an abort) is NOT STARTED and reported as PFAULT (PULSE_ENGINE). This path keeps no reason word.")
    else:
        tmin, tmax = pins["ramp_time_ms_min"], pins["ramp_time_ms_max"]
        out.append("; DRVI with a MILLISECOND ramp (INTERFACE section 7.2). Per move: t = ceil(1000 x SPEED / ACCEL) ms is written to both")
        out.append(";   ramp registers of the channel block (+8 and +9), SPEED to its maximum-speed register (+3, 32 bit) and 0 to its base")
        out.append(";   speed (+2), so the ramp spans 0 to SPEED under either reading of INTERFACE 7.1. The realised acceleration")
        out.append(";   1000 x SPEED / t is at most ACCEL (t is rounded up).")
        out.append(";   NOT STARTED, reported as PFAULT (PULSE_ENGINE) with the reason in D%d+a: SPEED outside %d..%d Hz, |DELTA| above %d," % (
            D_REASON, pins["speed_hz_min"], pins["speed_hz_max"], pins["count_abs_max"]))
        out.append(";   ACCEL above %d, t outside %d..%d ms (reason %d); a written register that does not read back (reason %d); no" % (
            accel_ceiling(pins), tmin, tmax, REASON_RANGE, REASON_READBACK))
        out.append(";   busy flag within the start timeout (reason %d); the channel's busy flag already ON in the request scan, for example" % REASON_TIMEOUT)
        out.append(";   a train still decelerating after an abort (reason %d). Range of t for a host: SPEED x 1000 / %d <= ACCEL <= SPEED x 1000 / %d." % (
            REASON_BUSY, tmax, tmin))
        rf = pins["ramp_enable_flag"]
        out.append(";   Ramp enable flag: %s. Abort: drive contact OFF (a decelerated stop, DOC)%s." % (
            ("%s held ON every scan (one flag for all channels)" % rf) if rf else "none driven",
            " plus the block's +9 pulse stop command, expected to stop at once" if pins["abort_stop_flag"] else ""))
        out.append(";   Private: D%d-D%d DMUL product, D%d-D%d DDIV quotient and remainder, D%d+a last t (ms), D%d+a reason." % (
            D_PROD, D_PROD + 3, D_QUOT, D_QUOT + 3, D_TLAST, D_REASON))
    out.append("; Known limits: a move that finishes in less than one scan may never show the busy flag and is then reported as a")
    if family == "PLSY":
        out.append(";   pulse-engine fault by the start timeout. DIR is set one scan before the first pulse; whether one scan is enough")
        out.append(";   setup time for the drive is UNKNOWN. A stop cuts or decelerates the train as the clone does (UNKNOWN).")
    else:
        out.append(";   pulse-engine fault by the start timeout. DDRVI drives DIR itself when it starts; no rung writes DIR, and the")
        out.append(";   DIR-to-first-pulse setup time is the clone's (UNKNOWN). A stop cuts or decelerates the train as the clone does (UNKNOWN).")
    out.append("; ----------------------------------------------------------------------------------------------")
    out.append("")

    rung("module B present: M%d ON, so module A stops refusing moves with RANGE" % M_BODY, ["LD M8000", "OUT M%d" % M_BODY])
    if ms and pins["ramp_enable_flag"]:
        rung("ramp enable %s held ON (one flag for all channels; OFF would mean no ramp)" % pins["ramp_enable_flag"],
             ["LD M8000", "OUT %s" % pins["ramp_enable_flag"]])
    for a in range(16):
        ax = pins["axes"][a]
        nm = names[a]
        busy, req, abort = "M%d" % (M_AX + 8 * a), "M%d" % (M_REQ + a), "M%d" % (M_ABORT + a)
        fin, pf, seen = "M%d" % (M_FIN + a), "M%d" % (M_PFAULT + a), "M%d" % (M_SEEN + a)
        delta, speed, accel = "D%d" % (D_BDELTA + 2 * a), "D%d" % (D_BSPEED + 2 * a), "D%d" % (D_BACCEL + 2 * a)
        pcount, pspeed = "D%d" % (D_PCOUNT + 2 * a), "D%d" % (D_PSPEED + 2 * a)
        pul, dr, hw, tm = ax["pul"], ax["dir"], ax["busy_flag"], "T%d" % (T_BASE + a)
        pos_on = ax["dir_positive_on"]
        tag = "axis %d (%s)" % (a, nm)
        rung("%s: a request or an abort clears the pulse-seen latch" % tag, ["LD %s" % req, "OR %s" % abort, "RST %s" % seen])
        if ms:
            _emit_ms_axis(rung, pins, a, tag, ax)
            continue
        rung("%s: channel still busy from an earlier train (busy flag %s ON in the request scan): not started, PFAULT" % (tag, hw),
             ["LD %s" % req, "AND %s" % hw, "SET %s" % pf])
        rung("%s: speed handed to the instruction" % tag, ["LD %s" % req, "ANI %s" % pf, "DMOV %s %s" % (speed, pspeed)])
        if family == "PLSY":
            rung("%s: DIR for a positive delta" % tag, ["LD %s" % req, "ANI %s" % pf, "ANDD>= %s K0" % delta, ("SET %s" if pos_on else "RST %s") % dr])
            rung("%s: DIR for a negative delta" % tag, ["LD %s" % req, "ANI %s" % pf, "ANDD< %s K0" % delta, ("RST %s" if pos_on else "SET %s") % dr])
            rung("%s: pulse count = delta for a positive delta" % tag, ["LD %s" % req, "ANI %s" % pf, "ANDD>= %s K0" % delta, "DMOV %s %s" % (delta, pcount)])
            rung("%s: pulse count = 0 - delta for a negative delta" % tag, ["LD %s" % req, "ANI %s" % pf, "ANDD< %s K0" % delta, "DSUB K0 %s %s" % (delta, pcount)])
        else:
            rung("%s: signed relative count handed to the instruction" % tag, ["LD %s" % req, "ANI %s" % pf, "DMOV %s %s" % (delta, pcount)])
            rung("%s: ramp register := ACCEL (pulses/s^2, as the table states)" % tag, ["LD %s" % req, "ANI %s" % pf, "DMOV %s %s" % (accel, ax["ramp_reg"])])
        rung("%s: BUSY on a request that was not refused" % tag, ["LD %s" % req, "ANI %s" % pf, "SET %s" % busy])
        # Not on the REQ scan: for PLSY, DIR settles one scan first; for DRVI the instruction drives DIR itself when it starts.
        drive = ["LD %s" % busy, "ANI %s" % abort, "ANI %s" % req]
        if family == "PLSY":
            drive.append("DPLSY %s %s %s" % (pspeed, pcount, pul))
        else:
            drive.append("DDRVI %s %s %s %s" % (pcount, pspeed, pul, dr))
        rung("%s: drive while BUSY (rung OFF on abort, stop or fault stops the instruction, cut or decelerated as the clone does)" % tag, drive)
        rung("%s: pulse-busy flag seen while BUSY, never in the request scan (the drive rung is OFF in it)" % tag,
             ["LD %s" % hw, "AND %s" % busy, "ANI %s" % req, "SET %s" % seen])
        rung("%s: finished = busy flag seen and now gone, still BUSY: FIN" % tag, ["LD %s" % seen, "ANI %s" % hw, "AND %s" % busy, "SET %s" % fin, "RST %s" % seen])
        rung("%s: start timeout runs while BUSY and no busy flag seen yet" % tag, ["LD %s" % busy, "ANI %s" % seen, "OUT %s K%d" % (tm, tmo)])
        rung("%s: start timeout expired: PFAULT (pulse engine did not start)" % tag, ["LD %s" % tm, "SET %s" % pf])
    rung("fault condition still present while any start timeout is expired", ["LD T%d" % T_BASE] + ["OR T%d" % (T_BASE + a) for a in range(1, 16)] + ["OUT M%d" % M_FC])
    out.append("; end of generated module B")
    return "\n".join(out) + "\n"


def _emit_ms_axis(rung, pins, a, tag, ax):
    """The per-axis rungs of the ms ramp path after the seen-latch rung (INTERFACE 7.2). Order inside the REQ scan:
    compute t, refuse what the instruction cannot take, refuse a channel whose busy flag is still ON (reason 4), write the block
    registers, read them back, then hand over and start."""
    busy, req, abort = "M%d" % (M_AX + 8 * a), "M%d" % (M_REQ + a), "M%d" % (M_ABORT + a)
    fin, pf, seen = "M%d" % (M_FIN + a), "M%d" % (M_PFAULT + a), "M%d" % (M_SEEN + a)
    delta, speed, accel = "D%d" % (D_BDELTA + 2 * a), "D%d" % (D_BSPEED + 2 * a), "D%d" % (D_BACCEL + 2 * a)
    pcount, pspeed = "D%d" % (D_PCOUNT + 2 * a), "D%d" % (D_PSPEED + 2 * a)
    pul, dr, hw, tm = ax["pul"], ax["dir"], ax["busy_flag"], "T%d" % (T_BASE + a)
    b = int(ax["d_block"][1:])
    base, vmax, tacc, tdec = "D%d" % (b + 2), "D%d" % (b + 3), "D%d" % (b + 8), "D%d" % (b + 9)
    stopf = "M%d" % (int(hw[1:]) + 9)
    prod, quot, tlast, why = "D%d" % D_PROD, "D%d" % D_QUOT, "D%d" % (D_TLAST + a), "D%d" % (D_REASON + a)
    cmax = pins["count_abs_max"]
    rung("%s: ramp time t = ceil(1000 x SPEED / ACCEL) ms into %s (DMUL product in %s-D%d, low 32 bits used); reason cleared" % (
        tag, quot, prod, D_PROD + 3),
        ["LD %s" % req, "MOV K0 %s" % why, "DMUL %s K1000 %s" % (speed, prod), "DADD %s %s %s" % (prod, accel, prod),
         "DSUB %s K1 %s" % (prod, prod), "DDIV %s %s %s" % (prod, accel, quot)])
    rung("%s: refuse what DDRVI cannot take: SPEED outside %d..%d Hz, |DELTA| above %d, ACCEL above %d, t outside %d..%d ms: PFAULT, reason %d" % (
        tag, pins["speed_hz_min"], pins["speed_hz_max"], cmax, accel_ceiling(pins), pins["ramp_time_ms_min"], pins["ramp_time_ms_max"],
        REASON_RANGE),
        ["LDD< %s K%d" % (speed, pins["speed_hz_min"]), "ORD> %s K%d" % (speed, pins["speed_hz_max"]),
         "ORD> %s K%d" % (delta, cmax), "ORD< %s K-%d" % (delta, cmax), "ORD> %s K%d" % (accel, accel_ceiling(pins)),
         "ORD< %s K%d" % (quot, pins["ramp_time_ms_min"]), "ORD> %s K%d" % (quot, pins["ramp_time_ms_max"]),
         "AND %s" % req, "SET %s" % pf, "MOV K%d %s" % (REASON_RANGE, why)])
    rung("%s: channel still busy from an earlier train (busy flag %s ON in the request scan): not started, PFAULT, reason %d" % (
        tag, hw, REASON_BUSY),
        ["LD %s" % req, "AND %s" % hw, "ANI %s" % pf, "SET %s" % pf, "MOV K%d %s" % (REASON_BUSY, why)])
    w = ["LD %s" % req, "ANI %s" % pf, "MOV K0 %s" % base, "DMOV %s %s" % (speed, vmax), "MOV %s %s" % (quot, tacc),
         "MOV %s %s" % (quot, tdec), "MOV %s %s" % (quot, tlast)]
    if pins["abort_stop_flag"]:
        w.append("RST %s" % stopf)
    rung("%s: block registers: base speed 0, maximum speed := SPEED, acceleration and deceleration time := t%s" % (
        tag, ", pulse stop command released" if pins["abort_stop_flag"] else ""), w)
    rung("%s: read back what was written; a register that did not take its value refuses the move: PFAULT, reason %d" % (tag, REASON_READBACK),
         ["LD<> %s %s" % (tacc, quot), "OR<> %s %s" % (tdec, quot), "ORD<> %s %s" % (vmax, speed), "OR<> %s K0" % base,
          "AND %s" % req, "ANI %s" % pf, "SET %s" % pf, "MOV K%d %s" % (REASON_READBACK, why)])
    rung("%s: speed and signed relative count handed to the instruction" % tag,
         ["LD %s" % req, "ANI %s" % pf, "DMOV %s %s" % (speed, pspeed), "DMOV %s %s" % (delta, pcount)])
    rung("%s: BUSY on a request that was not refused" % tag, ["LD %s" % req, "ANI %s" % pf, "SET %s" % busy])
    rung("%s: drive while BUSY (rung OFF on abort, stop or fault: a decelerated stop, DOC)" % tag,
         ["LD %s" % busy, "ANI %s" % abort, "ANI %s" % req, "DDRVI %s %s %s %s" % (pcount, pspeed, pul, dr)])
    if pins["abort_stop_flag"]:
        rung("%s: abort sets the pulse stop command %s (block +9; expected to stop the train at once, GUESS)" % (tag, stopf),
             ["LD %s" % abort, "SET %s" % stopf])
    rung("%s: pulse-busy flag seen while BUSY, never in the request scan (the drive rung is OFF in it)" % tag,
         ["LD %s" % hw, "AND %s" % busy, "ANI %s" % req, "SET %s" % seen])
    rung("%s: finished = busy flag seen and now gone, still BUSY: FIN" % tag, ["LD %s" % seen, "ANI %s" % hw, "AND %s" % busy, "SET %s" % fin, "RST %s" % seen])
    rung("%s: start timeout runs while BUSY and no busy flag seen yet" % tag, ["LD %s" % busy, "ANI %s" % seen, "OUT %s K%d" % (tm, pins["start_timeout_ms"] // 10)])
    rung("%s: start timeout expired: PFAULT (pulse engine did not start), reason %d" % (tag, REASON_TIMEOUT),
         ["LD %s" % tm, "SET %s" % pf, "MOV K%d %s" % (REASON_TIMEOUT, why)])


def splice(il_text, block):
    """Replace everything between the insertion markers of an IL text. Raises Refusal if the markers are not exactly once each."""
    lines = il_text.split("\n")
    b = [i for i, ln in enumerate(lines) if ln.strip() == ";@B_INSERT_BEGIN"]
    e = [i for i, ln in enumerate(lines) if ln.strip() == ";@B_INSERT_END"]
    if len(b) != 1 or len(e) != 1 or b[0] >= e[0]:
        raise Refusal(["the IL does not hold ';@B_INSERT_BEGIN' and ';@B_INSERT_END' exactly once each, in that order"])
    return "\n".join(lines[:b[0] + 1] + block.rstrip("\n").split("\n") + lines[e[0]:])


# ------------------------------------------------------------------------------------------------ best-estimate build
GUESS_TOP = ("family", "start_timeout_ms", "ramp_reg_unit", "ramp_time_ms_min", "ramp_time_ms_max", "speed_hz_min",
             "speed_hz_max", "count_abs_max", "ramp_enable_flag", "abort_stop_flag")
GUESS_AXIS = ("dir_positive_on", "d_block", "ramp_reg")
CAP_TAGS = ("CAP_Z_MAX_SPEED", "CAP_Z_MAX_ACCEL", "CAP_R_MAX_SPEED", "CAP_R_MAX_ACCEL")
GUESS_LABELS = ("DOC", "CHAT", "INFERRED", "GUESS", "PROPOSAL", "UNATTRIBUTED")
GUESS_MARK = "BEST ESTIMATE"


def _entry_problems(where, e, want_values=False):
    if not isinstance(e, dict):
        return ["%s is not an object" % where]
    p = []
    if e.get("label") not in GUESS_LABELS:
        p.append("%s.label %r is not one of %s (a guess file never claims a measurement)" % (where, e.get("label"), "/".join(GUESS_LABELS)))
    if not isinstance(e.get("why"), str) or len(e["why"].strip()) < 20:
        p.append("%s.why must say where the value comes from" % where)
    if not isinstance(e.get("settled_by"), str) or not e["settled_by"].strip():
        p.append("%s.settled_by must name the bench test that replaces the value" % where)
    if want_values:
        if not isinstance(e.get("values"), list) or len(e["values"]) != EXPECTED_AXES:
            p.append("%s.values must list %d values, one per axis" % (where, EXPECTED_AXES))
    elif "value" not in e:
        p.append("%s has no value" % where)
    return p


def apply_guess(pins, guess):
    """Fill the null bench facts of pins from a best-estimate file. Returns (table, used, kept, caps):
    table  a deep copy of pins, with only its null fields filled (pins itself is never modified),
    used   [(field, value, label)] for every field taken from the guess file,
    kept   [(field, pins value, guess value)] where pins already had a different value (pins wins, always),
    caps   {tag: (value, label)} for the ;@CAP_* lines.
    Raises Refusal if the guess file is malformed, is for another layout, or claims a measurement, and if its millisecond-path
    d_block or ramp_reg would be mixed with a ramp_reg_unit other than "ms"."""
    if not isinstance(guess, dict):
        raise Refusal(["the guess file is not an object"])
    problems = []
    if guess.get("layout_id") != pins.get("layout_id"):
        problems.append("the guess file is for layout %r, axis_pins.json for %r" % (guess.get("layout_id"), pins.get("layout_id")))
    if GUESS_MARK not in str(guess.get("_status", "")):
        problems.append("the guess file's _status does not say %r" % GUESS_MARK)
    top, axes_g, caps_g = guess.get("top", {}), guess.get("axes", {}), guess.get("caps", {})
    if not isinstance(top, dict) or not isinstance(axes_g, dict) or not isinstance(caps_g, dict):
        raise Refusal(problems + ["the guess file needs objects 'top', 'axes' and 'caps'"])
    for k in sorted(set(top) - set(GUESS_TOP)):
        problems.append("top.%s is not a field this generator fills" % k)
    for k in sorted(set(axes_g) - set(GUESS_AXIS)):
        problems.append("axes.%s is not a field this generator fills" % k)
    for k in sorted(set(caps_g) - set(CAP_TAGS)):
        problems.append("caps.%s is not a CAP line of head_v0.il.txt" % k)
    for k, e in top.items():
        problems.extend(_entry_problems("top.%s" % k, e))
    for k, e in axes_g.items():
        problems.extend(_entry_problems("axes.%s" % k, e, want_values=True))
    for k, e in caps_g.items():
        problems.extend(_entry_problems("caps.%s" % k, e))
        v = e.get("value") if isinstance(e, dict) else None
        if isinstance(v, bool) or not isinstance(v, int) or not 1 <= v <= 2 ** 31 - 1:
            problems.append("caps.%s value %r must be an integer from 1 to 2147483647" % (k, v))
    if not isinstance(pins.get("axes"), list) or len(pins["axes"]) != EXPECTED_AXES:
        problems.append("axis_pins.json must list %d axes" % EXPECTED_AXES)
    if problems:
        raise Refusal(problems)
    table = copy.deepcopy(pins)
    used, kept = [], []
    for k in GUESS_TOP:
        if k not in top:
            continue
        gv, lab = top[k]["value"], top[k]["label"]
        if table.get(k) is None:
            table[k] = gv
            used.append((k, gv, lab))
        elif table[k] != gv:
            kept.append((k, table[k], gv))
    # The guess file's d_block and ramp_reg are the channel blocks of the millisecond path (ramp_reg is the +8 acceleration-time
    # word). Under any other unit they would be written as a 32-bit pulses/s^2 value across the two time words, which
    # axis_pins.json _source forbids. A unit kept from axis_pins.json therefore cannot be mixed with them.
    ms_only = [k for k in ("d_block", "ramp_reg") if k in axes_g]
    if ms_only and table.get("ramp_reg_unit") != "ms":
        unit = table.get("ramp_reg_unit")
        if pins.get("ramp_reg_unit") is not None:
            where = "kept from axis_pins.json"
        elif isinstance(top.get("ramp_reg_unit"), dict) and top["ramp_reg_unit"].get("value") is not None:
            where = "from the guess file"
        else:
            where = "neither file gives one"
        raise Refusal(["the completed table's ramp_reg_unit is %r (%s), but the guess file's %s are millisecond-path values (the time "
                       "words of the channel blocks); refusing to mix units. Never fill ramp_reg with a D8xxx time word under the unit "
                       "pulses_per_s2 (axis_pins.json _source)." % (unit, where, " and ".join(ms_only))])
    for k in GUESS_AXIS:
        if k not in axes_g:
            continue
        lab = axes_g[k]["label"]
        for a, ax in enumerate(table["axes"]):
            if not isinstance(ax, dict):
                continue
            gv = axes_g[k]["values"][a]
            if ax.get(k) is None:
                ax[k] = gv
                used.append(("axes[%d].%s" % (a, k), gv, lab))
            elif ax[k] != gv:
                kept.append(("axes[%d].%s" % (a, k), ax[k], gv))
    caps = {k: (caps_g[k]["value"], caps_g[k]["label"]) for k in CAP_TAGS if k in caps_g}
    return table, used, kept, caps


_CAP_LINE = re.compile(r"^(\s*DMOV\s+)K(-?\d+)(\s+D\d+\s+;@(\w+))(.*)$")


def patch_caps(il_text, caps):
    """Put the guessed ceilings into the ;@CAP_* lines of an IL text, only where the line still holds K0.
    Returns (text, used, kept): used [(tag, value)], kept [(tag, value already in the line)]. Raises Refusal if a tag is
    not found exactly once."""
    lines = il_text.split("\n")
    used, kept = [], []
    for tag, (value, label) in sorted(caps.items()):
        hits = [i for i, ln in enumerate(lines) if not ln.strip().startswith(";") and re.search(r";@%s\b" % tag, ln)]
        if len(hits) != 1:
            raise Refusal(["the IL holds the line ;@%s %d times, not once" % (tag, len(hits))])
        m = _CAP_LINE.match(lines[hits[0]])
        if not m or m.group(4) != tag:
            raise Refusal(["the ;@%s line is not 'DMOV K<n> D<m> ;@%s'" % (tag, tag)])
        if int(m.group(2)) != 0:
            kept.append((tag, int(m.group(2))))
            continue
        lines[hits[0]] = "%sK%d%s ; %s from axis_pins.guess.json, NOT MEASURED%s" % (m.group(1), value, m.group(3), label, m.group(5))
        used.append((tag, value))
    return "\n".join(lines), used, kept


def cap_values(il_text):
    """{tag: K value} of the ;@CAP_* instruction lines of an IL text. Comment lines are skipped."""
    out = {}
    for ln in il_text.split("\n"):
        if ln.strip().startswith(";"):
            continue
        m = _CAP_LINE.match(ln)
        if m and m.group(4) in CAP_TAGS:
            out[m.group(4)] = int(m.group(2))
    return out


def guess_banner(used, kept, cap_used, cap_kept, pins_sha, guess_sha, cap_zero=None):
    """Comment lines that open a best-estimate build. Empty list when nothing was guessed.
    cap_zero lists the CAP tags whose line still holds K0 in the spliced IL, or is None when no IL was spliced. The banner says
    that ARM is possible only when cap_zero is an empty list: module A refuses ARM while any ceiling is 0."""
    if not used and not cap_used:
        return []
    arm_possible = cap_zero is not None and not cap_zero
    bar = "; " + "=" * 110
    out = [bar,
           "; BEST-ESTIMATE BUILD. NOT FOR THE HEAD. BENCH ONLY, with nothing connected but test loads (LEDs, a scope).",
           "; Written 2026-11-02 on the owner's instruction to fill every unknown with the closest estimate. NOTHING here is MEASURED.",
           "; Values that axis_pins.json leaves null were taken from axis_pins.guess.json (sha256 %s)." % (guess_sha or "(not given)"),
           "; axis_pins.json sha256 %s. Every line below is a guess, a document value or an inference, never a measurement." % (pins_sha or "(not given)"),
           "; Each value is replaced by the bench test named for it in axis_pins.guess.json (settled_by). Gates G0-G8 stay NOT PASSED.",
           "; Outputs at STOP, power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone. Not a safety function:",
           ";   the E-stop is single-channel and needs a person; no controller or drive enforces a travel limit on any axis."]
    groups = {}
    for field, value, label in used:
        key = re.sub(r"axes\[\d+\]\.", "axes[*].", field)
        groups.setdefault((key, label), []).append(value)
    out.append("; Filled from the guess file (field = value, label):")
    for (key, label), vals in groups.items():
        distinct = sorted(set(json.dumps(v) for v in vals))
        shown = distinct[0] if len(distinct) == 1 else " ".join(json.dumps(v) for v in vals)
        per_axis = key.startswith("axes[*]")
        out.append(";   %s = %s  (%s%s)" % (key, shown, label, (", %d axes" % len(vals)) if per_axis else ""))
    for tag, value in cap_used:
        out.append(";   %s = %d  (in the line tagged %s; NOT MEASURED; %s)"
                   % (tag, value, tag, "ARM is possible with this build" if arm_possible else "ARM stays refused with this build, see below"))
    for field, mine, theirs in kept:
        out.append(";   kept from axis_pins.json: %s = %s (the guess file says %s)" % (field, mine, theirs))
    for tag, value in cap_kept:
        out.append(";   kept from the IL: %s = %d (the line was not K0)" % (tag, value))
    if cap_zero:
        out.append(";   ARM stays refused with this build: module A refuses ARM while any ceiling is 0, and %d of the %d CAP lines still"
                   % (len(cap_zero), len(CAP_TAGS)))
        out.append(";   hold K0 (%s; neither guessed nor measured)." % " ".join(cap_zero))
    out.append(bar)
    return out


# ------------------------------------------------------------------------------------------------ command line
def _refuse(problems, pins_path):
    sys.stderr.write("gen_axis_blocks.py: REFUSED. Nothing was emitted and nothing was written.\n")
    sys.stderr.write("%d required value(s) are null or invalid in %s:\n" % (len(problems), pins_path))
    for p in problems[:40]:
        sys.stderr.write("  - %s\n" % p)
    if len(problems) > 40:
        sys.stderr.write("  ... and %d more\n" % (len(problems) - 40))
    sys.stderr.write("Module B is BLOCKED on bench measurements (no document gives these values). Fill axis_pins.json from them,\n"
                     "with a source for every value, never from a guess. Until then module A rejects every move with RANGE.\n"
                     "A best-estimate build for the bench is separate: --guess axis_pins.guess.json (marked, never merged into axis_pins.json).\n")
    return 2


TOP_NOTE = ("; In THIS file module B IS present: a best-estimate build, generated and inserted at the B_INSERT_BEGIN marker. Any module A\n"
            ";   comment that says module B is not here predates it; for this file the banner above is what holds.\n"
            ";   This build is GENERATED: the IL by gen_axis_blocks.py --guess, its drawing from the IL by check_il_parity.py --draw.\n"
            ";   Any module A comment that calls it hand-maintained predates it too. Never edit either file; change axis_pins.json or\n"
            ";   axis_pins.guess.json and regenerate both (LADDER-README sections 7 and 9).\n")

# Bench rule R8 (docs/HEAD-PLC.md 6.1, BENCH-FA R8) keeps these special devices untouched until the bench shows what they
# hold: the manual gives D8410 to D8416 and D8438 (and M8438) to COM2 and lists D8419 with its scope unstated
# (HARDWARE-FINDINGS 25.4). r8_note() names, from the table actually used, every axis whose move writes inside this span.
R8_SPAN_D = frozenset(list(range(8410, 8420)) + [8438])
R8_SPAN_M = frozenset([8438])


def _words(ns):
    """'D8412 to D8414, D8418 and D8419': runs of three or more as 'to', the rest listed, the last joined with 'and'."""
    ns, parts, i = sorted(ns), [], 0
    while i < len(ns):
        j = i
        while j + 1 < len(ns) and ns[j + 1] == ns[j] + 1:
            j += 1
        if j - i >= 2:
            parts.append("D%d to D%d" % (ns[i], ns[j]))
        else:
            parts.extend("D%d" % n for n in ns[i:j + 1])
        i = j + 1
    return parts[0] if len(parts) == 1 else ", ".join(parts[:-1]) + " and " + parts[-1]


def r8_note(table):
    """Comment lines naming each axis whose move, in the module B emitted from this table, writes inside the R8 span.
    Empty when none does (for example a PLSY or pulses/s^2 table, which writes no channel word). Only the ms ramp path writes
    channel words: the +2, +3/+4 (one 32-bit write), +8 and +9 words of d_block, and on an abort the busy flag's +9 bit."""
    if not (table.get("family") == "DRVI" and table.get("ramp_reg_unit") == "ms"):
        return ""
    rows = []
    for a, ax in enumerate(table.get("axes") or []):
        db, hw = ax.get("d_block"), ax.get("busy_flag")
        if not (isinstance(db, str) and db[:1] == "D" and db[1:].isdigit()):
            continue
        b = int(db[1:])
        written = {b + 2, b + 3, b + 4, b + 8, b + 9}
        inside = written & R8_SPAN_D
        m_in = [int(hw[1:]) + 9] if isinstance(hw, str) and hw[1:].isdigit() and int(hw[1:]) + 9 in R8_SPAN_M else []
        if not inside and not m_in:
            continue
        outside = written - R8_SPAN_D
        what = _words(inside) if inside else ""
        if m_in:
            what += (" and " if what else "") + "M%d on an abort" % m_in[0]
        rows.append(";     axis %d (channel %s): %s%s.\n" % (
            a, ax.get("pul", "?"), what, "" if not outside else " (its other writes, %s, lie outside the span)" % _words(outside)))
    if not rows:
        return ""
    return ("".join([";   Bench rule R8 keeps D8410 to D8419, M8438 and D8438 untouched (HARDWARE-FINDINGS 25.4 gives D8410 to D8416, M8438\n",
                     ";   and D8438 to COM2 and lists D8419 with its scope unstated). A move of these axes writes inside that span:\n"] + rows +
                    [";   No move on those axes goes through this build until hamed resolves the COM2 collision (T15-14) and changes R8\n",
                     ";   (BENCH-FA R8 and card T18); plc_bench.py refuses them. The build itself holds their rungs and does not refuse a move.\n"]))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Generate module B for head_v0.il.txt. Refuses while axis_pins.json has a null.")
    ap.add_argument("--pins", default=DEFAULT_PINS)
    ap.add_argument("--regmap", default=DEFAULT_REGMAP)
    ap.add_argument("--guess", default=None, help="best-estimate file (axis_pins.guess.json): fills ONLY the fields axis_pins.json leaves "
                    "null; the output is marked BEST-ESTIMATE and an --out for it must have '.guess.' in its file name")
    ap.add_argument("--out", default=None, help="write here instead of stdout; the file must not exist yet (it is created exclusively and never overwritten)")
    ap.add_argument("--splice-into", default=None, help="IL file whose insertion point receives module B; needs --out")
    args = ap.parse_args(argv)

    def real(p):
        return os.path.realpath(p)

    guarded = {real(args.pins), real(args.regmap)}
    if args.guess:
        guarded.add(real(args.guess))
    if args.splice_into:
        guarded.add(real(args.splice_into))
        if not args.out:
            sys.stderr.write("gen_axis_blocks.py: --splice-into needs --out (the source file is never overwritten)\n")
            return 3
    if args.out and real(args.out) in guarded:
        sys.stderr.write("gen_axis_blocks.py: REFUSED. --out %s names an input file; inputs are never overwritten.\n" % args.out)
        return 2
    try:
        pins, sha = load_json(args.pins)
        regmap, _ = load_json(args.regmap)
        guess, gsha = load_json(args.guess) if args.guess else (None, "")
    except (OSError, ValueError) as e:
        sys.stderr.write("gen_axis_blocks.py: cannot read an input: %s\n" % e)
        return 3
    try:
        try:
            table, used, kept, caps = apply_guess(pins, guess) if args.guess else (pins, [], [], {})
        except Refusal as r:
            return _refuse(r.problems, args.guess)
        il = None
        cap_used, cap_kept, cap_zero = [], [], None
        if args.splice_into:
            with open(args.splice_into, "r", encoding="utf-8") as f:
                il = f.read()
            if caps:
                il, cap_used, cap_kept = patch_caps(il, caps)
            held = cap_values(il)
            cap_zero = [t for t in CAP_TAGS if held.get(t, 0) == 0]
        banner = guess_banner(used, kept, cap_used, cap_kept, sha, gsha, cap_zero=cap_zero)
        text = emit(table, regmap, sha, banner=banner)
        if il is not None:
            text = splice(il, text)
            if banner:
                text = "\n".join(banner) + "\n" + TOP_NOTE + r8_note(table) + text
    except Refusal as r:
        return _refuse(r.problems, args.pins)
    except OSError as e:
        sys.stderr.write("gen_axis_blocks.py: cannot read an input: %s\n" % e)
        return 3
    if banner and args.out and ".guess." not in os.path.basename(args.out):
        sys.stderr.write("gen_axis_blocks.py: REFUSED. This build carries guessed values, so --out must have '.guess.' in its file name "
                         "(for example head_v0.guess.il.txt). Nothing was written.\n")
        return 2
    if args.out:
        try:
            with open(args.out, "x", encoding="utf-8") as f:
                f.write(text)
        except FileExistsError:
            sys.stderr.write("gen_axis_blocks.py: REFUSED. --out %s already exists; the generator never overwrites a file. "
                             "Name a new file, or remove the old one yourself.\n" % args.out)
            return 2
        except OSError as e:
            sys.stderr.write("gen_axis_blocks.py: cannot create %s: %s\n" % (args.out, e))
            return 3
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
