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
  DRVI  relative moves: one DDRVI per axis, ramp register written with the contract ACCEL as it is. Emitted only when the
        table says the clone's ramp register takes pulses/s^2 (ramp_reg_unit); no unit conversion exists here.
        DDRVI drives the DIR output itself with the FX3U convention (ON = positive), so dir_positive_on must be true.

Run:  python3 -I gen_axis_blocks.py [--pins axis_pins.json] [--regmap ../regmap.json] [--out FILE]
                                    [--splice-into head_v0.il.txt --out NEW_FILE]
Standard library only.
"""
import argparse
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
EXPECTED_AXES = 16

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

    if family == "DRVI":
        u = pins.get("ramp_reg_unit")
        if u is None:
            problems.append("NULL ramp_reg_unit: the unit of the clone's ramp register is unknown")
        elif u != "pulses_per_s2":
            problems.append("ramp_reg_unit %r: REFUSED, no conversion from the contract ACCEL (pulses/s^2) is implemented, and "
                            "INTERFACE section 7 says to reject what cannot be realised, never to substitute" % (u,))

    reserved = pins.get("reserved_outputs")
    if not isinstance(reserved, list) or not reserved or not all(isinstance(x, str) and _Y.match(x) for x in reserved):
        problems.append("reserved_outputs must list the valve outputs (Y40-Y47) and is missing or malformed")
        reserved = []

    axes = pins.get("axes")
    if not isinstance(axes, list) or len(axes) != EXPECTED_AXES:
        problems.append("axes must be a list of %d entries" % EXPECTED_AXES)
        return problems

    used_pins, used_busy, used_ramp = {}, {}, {}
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
        if family == "DRVI":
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
                    else:
                        for k in (n, n + 1):
                            if k in used_ramp:
                                problems.append("%s.ramp_reg %s overlaps the 32-bit ramp register of %s" % (tag, rr, used_ramp[k]))
                                break
                        else:
                            used_ramp[n] = used_ramp[n + 1] = tag
    return problems


# ------------------------------------------------------------------------------------------------ emitter
def emit(pins, regmap, pins_sha=""):
    """Module B as instruction list text. Raises Refusal when the table is unusable. Pure: reads nothing, writes nothing."""
    problems = check_table(pins, regmap)
    if problems:
        raise Refusal(problems)
    layout, names = regmap_axes(regmap)
    family = pins["family"]
    tmo = pins["start_timeout_ms"] // 10
    out, n = [], [0]

    def rung(title, instrs):
        n[0] += 1
        out.append("; B%04d [S4] %s" % (n[0], title))
        out.extend(instrs)
        out.append("")

    out.append("; ----------------------------------------------------------------------------------------------")
    out.append("; MODULE B, GENERATED by gen_axis_blocks.py. Do not edit by hand; change axis_pins.json and regenerate.")
    out.append("; family: %s   layout id: 0x%04X   axis_pins.json sha256: %s" % (family, layout, pins_sha or "(not given)"))
    out.append("; STATUS: NOT compiled in GX Works2 and NOT run on the clone or on any PLC. CLONE-DEPENDENT: every instruction,")
    out.append(";   pin, busy flag and ramp register below comes from the table, whose values are facts of the clone board.")
    out.append("; Outputs at STOP, power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone. The valve policy of")
    out.append(";   module A cannot override a hardware default. This block is not a safety function; the E-stop needs a person.")
    out.append("; Interface (DEVICES.md section 3): in M%d+a REQ, M%d+a ABORT, D%d+2a DELTA, D%d+2a SPEED, D%d+2a ACCEL;" % (M_REQ, M_ABORT, D_BDELTA, D_BSPEED, D_BACCEL))
    out.append(";   out M%d+8a BUSY, M%d+a FIN, M%d+a PFAULT, M%d BODY, M%d FAULT_CONDITION. Private: M%d+a, D%d-D%d, T%d-T%d." % (
        M_AX, M_FIN, M_PFAULT, M_BODY, M_FC, M_SEEN, D_PCOUNT, D_PSPEED + 31, T_BASE, T_BASE + 15))
    if family == "PLSY":
        out.append("; PLSY = FIXED-RATE TEST BODY. ACCEL is NOT honoured: every move runs at constant SPEED. This deviates from INTERFACE")
        out.append(";   section 7 and is for bench measurement only. Do not use it for production.")
    else:
        out.append("; DRVI: ACCEL is written to the clone's ramp register unconverted (the table states that register takes pulses/s^2).")
    out.append("; Known limits: a move that finishes in less than one scan may never show the busy flag and is then reported as a")
    out.append(";   pulse-engine fault by the start timeout. DIR is set one scan before the first pulse; whether one scan is enough")
    out.append(";   setup time for the drive is UNKNOWN. A stop cuts or decelerates the train as the clone does (UNKNOWN).")
    out.append("; ----------------------------------------------------------------------------------------------")
    out.append("")

    rung("module B present: M%d ON, so module A stops refusing moves with RANGE" % M_BODY, ["LD M8000", "OUT M%d" % M_BODY])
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
        rung("%s: speed handed to the instruction" % tag, ["LD %s" % req, "DMOV %s %s" % (speed, pspeed)])
        if family == "PLSY":
            rung("%s: DIR for a positive delta" % tag, ["LD %s" % req, "ANDD>= %s K0" % delta, ("SET %s" if pos_on else "RST %s") % dr])
            rung("%s: DIR for a negative delta" % tag, ["LD %s" % req, "ANDD< %s K0" % delta, ("RST %s" if pos_on else "SET %s") % dr])
            rung("%s: pulse count = delta for a positive delta" % tag, ["LD %s" % req, "ANDD>= %s K0" % delta, "DMOV %s %s" % (delta, pcount)])
            rung("%s: pulse count = 0 - delta for a negative delta" % tag, ["LD %s" % req, "ANDD< %s K0" % delta, "DSUB K0 %s %s" % (delta, pcount)])
        else:
            rung("%s: signed relative count handed to the instruction" % tag, ["LD %s" % req, "DMOV %s %s" % (delta, pcount)])
            rung("%s: ramp register := ACCEL (pulses/s^2, as the table states)" % tag, ["LD %s" % req, "DMOV %s %s" % (accel, ax["ramp_reg"])])
        rung("%s: BUSY on a request" % tag, ["LD %s" % req, "SET %s" % busy])
        drive = ["LD %s" % busy, "ANI %s" % abort, "ANI %s" % req]      # not on the REQ scan: DIR settles one scan first
        if family == "PLSY":
            drive.append("DPLSY %s %s %s" % (pspeed, pcount, pul))
        else:
            drive.append("DDRVI %s %s %s %s" % (pcount, pspeed, pul, dr))
        rung("%s: drive while BUSY (rung OFF on abort, stop or fault cuts the instruction)" % tag, drive)
        rung("%s: pulse-busy flag seen while BUSY" % tag, ["LD %s" % hw, "AND %s" % busy, "SET %s" % seen])
        rung("%s: finished = busy flag seen and now gone, still BUSY: FIN" % tag, ["LD %s" % seen, "ANI %s" % hw, "AND %s" % busy, "SET %s" % fin, "RST %s" % seen])
        rung("%s: start timeout runs while BUSY and no busy flag seen yet" % tag, ["LD %s" % busy, "ANI %s" % seen, "OUT %s K%d" % (tm, tmo)])
        rung("%s: start timeout expired: PFAULT (pulse engine did not start)" % tag, ["LD %s" % tm, "SET %s" % pf])
    rung("fault condition still present while any start timeout is expired", ["LD T%d" % T_BASE] + ["OR T%d" % (T_BASE + a) for a in range(1, 16)] + ["OUT M%d" % M_FC])
    out.append("; end of generated module B")
    return "\n".join(out) + "\n"


def splice(il_text, block):
    """Replace everything between the insertion markers of an IL text. Raises Refusal if the markers are not exactly once each."""
    lines = il_text.split("\n")
    b = [i for i, ln in enumerate(lines) if ln.strip() == ";@B_INSERT_BEGIN"]
    e = [i for i, ln in enumerate(lines) if ln.strip() == ";@B_INSERT_END"]
    if len(b) != 1 or len(e) != 1 or b[0] >= e[0]:
        raise Refusal(["the IL does not hold ';@B_INSERT_BEGIN' and ';@B_INSERT_END' exactly once each, in that order"])
    return "\n".join(lines[:b[0] + 1] + block.rstrip("\n").split("\n") + lines[e[0]:])


# ------------------------------------------------------------------------------------------------ command line
def _refuse(problems, pins_path):
    sys.stderr.write("gen_axis_blocks.py: REFUSED. Nothing was emitted and nothing was written.\n")
    sys.stderr.write("%d required value(s) are null or invalid in %s:\n" % (len(problems), pins_path))
    for p in problems[:40]:
        sys.stderr.write("  - %s\n" % p)
    if len(problems) > 40:
        sys.stderr.write("  ... and %d more\n" % (len(problems) - 40))
    sys.stderr.write("Module B is BLOCKED on bench measurements (no document gives these values). Fill axis_pins.json from them,\n"
                     "with a source for every value, never from a guess. Until then module A rejects every move with RANGE.\n")
    return 2


def main(argv=None):
    ap = argparse.ArgumentParser(description="Generate module B for head_v0.il.txt. Refuses while axis_pins.json has a null.")
    ap.add_argument("--pins", default=DEFAULT_PINS)
    ap.add_argument("--regmap", default=DEFAULT_REGMAP)
    ap.add_argument("--out", default=None, help="write here instead of stdout; the file must not exist yet (it is created exclusively and never overwritten)")
    ap.add_argument("--splice-into", default=None, help="IL file whose insertion point receives module B; needs --out")
    args = ap.parse_args(argv)

    def real(p):
        return os.path.realpath(p)

    guarded = {real(args.pins), real(args.regmap)}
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
    except (OSError, ValueError) as e:
        sys.stderr.write("gen_axis_blocks.py: cannot read an input: %s\n" % e)
        return 3
    try:
        text = emit(pins, regmap, sha)
        if args.splice_into:
            with open(args.splice_into, "r", encoding="utf-8") as f:
                text = splice(f.read(), text)
    except Refusal as r:
        return _refuse(r.problems, args.pins)
    except OSError as e:
        sys.stderr.write("gen_axis_blocks.py: cannot read an input: %s\n" % e)
        return 3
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
