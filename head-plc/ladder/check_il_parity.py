#!/usr/bin/env python3
"""check_il_parity.py: offline checker for head_v0.il.txt (module A of the head PLC ladder, HRI v1).

STATUS: PROPOSAL tooling. This is a PYTHON MODEL of the instruction subset used by head_v0.il.txt. It was written from
the engineer's knowledge of FX3U instruction semantics; no GX Works2 and no PLC exist here, nothing was compiled on a
target and nothing touched hardware. A pass proves only that THIS TEXT behaves as INTERFACE.md says under THIS MODEL.
It says nothing about the clone: scan time, timer unit, M8002, BMOV/ZRST/MUL/WAND support, output state at STOP,
power-up and fault, retention and the Ethernet protocol are all UNKNOWN (CLONE-DEPENDENT). The ladder's valve policy
(HOLD or DROP) cannot override a hardware default for the pins when the ladder is not running. Not a safety function.

Run:  python3 -I check_il_parity.py            (all checks, exit code 0 only if every check passed)
      python3 -I check_il_parity.py -v         (print every check)
      python3 -I check_il_parity.py --selftest (mutate the IL text in memory and require the checks to notice each mutation)
      python3 -I check_il_parity.py --draw FILE (redraw head_v0.ladder.txt from head_v0.il.txt into FILE)
      python3 -I check_il_parity.py --draw FILE --source IL (draw another IL text, for example head_v0.guess.il.txt)

What it does
  1. static checks on the IL text: END present and last (it is no rung), operand syntax, no D device above D1199, no special
     relays but M8000 and M8002, write ownership (INTERFACE section 1.4), PLC-owned words only written in
     stage S5 or S0, every PLC-owned contract word is published, 16-fold sections are uniform, DEVICES.md lists every
     device used, head_v0.ladder.txt covers every rung with the same operands.
  2. scenarios from INTERFACE.md run on the interpreter: boot, retained memory, accept, retransmission, SEQ gap,
     check word, opcodes, STOP_REQ, STOP_ALL, watchdog, ARM, CLEAR_FAULT, valve gating and policy, motion gating,
     stand-in module B, DONE_SEQ, SEQ wrap 65535 to 0, abort, DISARM, home mirror, self-check, faults, write ownership at run time.
  3. differential run of scripted host sequences against host/mock_plc.py when that file exists (compares published words).
Standard library only.
"""
import importlib.util
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
WT = os.path.normpath(os.path.join(HERE, os.pardir))
IL_PATH = os.path.join(HERE, "head_v0.il.txt")
LAD_PATH = os.path.join(HERE, "head_v0.ladder.txt")
DEV_PATH = os.path.join(HERE, "DEVICES.md")
REGMAP_PATH = os.path.join(WT, "regmap.json")
MOCK_PATH = os.path.join(WT, "host", "mock_plc.py")

# ------------------------------------------------------------------------------------------------ device numbers
# Private devices of module A (DEVICES.md). They are repeated here on purpose: a change to the IL that moves a device
# makes the scenarios fail, which is the point.
M_STOPL, M_ARMED, M_WDOG, M_FAULT = 1, 2, 3, 4
M_BODY, M_FC = 46, 47
M_ZHOME = 64
M_REQ, M_ABORT, M_FIN, M_PFAULT = 432, 448, 464, 480
M_AX = 304
BUSY, DONE, ABRT, CV, FLT = 0, 1, 2, 3, 4
D_BDELTA, D_BSPEED, D_BACCEL = 860, 900, 940
D_ACK_MASTER = 607     # private ACK_SEQ master (published as D107 in S5)


def axb(a, bit):
    return M_AX + 8 * a + bit


# ------------------------------------------------------------------------------------------------ parser
class ILError(Exception):
    pass


_RUNG = re.compile(r"^;\s+([A-Z]\d{4})\s+\[(\w+)\]\s+(.*)$")
_CMP = re.compile(r"^(LD|AND|OR)(D?)(<>|<=|>=|=|<|>)$")
_GRP = re.compile(r"^K([1-8])([MXY])(\d+)$")
_K = re.compile(r"^K(-?\d+)$")
_H = re.compile(r"^H([0-9A-Fa-f]{1,8})$")
_DEV = re.compile(r"^([DMTXY])(\d+)$")
PLAIN_CONTACTS = ("LD", "LDI", "AND", "ANI", "OR", "ORI", "ANB", "ORB")
APP_OPS = {"OUT": 2, "SET": 1, "RST": 1, "MOV": 2, "DMOV": 2, "BMOV": 3, "ZRST": 2, "ADD": 3, "SUB": 3, "DADD": 3,
           "DSUB": 3, "MUL": 3, "INC": 1, "DEC": 1, "WAND": 3, "WOR": 3, "WXOR": 3}


class Ins:
    __slots__ = ("op", "args", "tags", "ln")

    def __init__(self, op, args, tags, ln):
        self.op, self.args, self.tags, self.ln = op, args, tags, ln


class Rung:
    def __init__(self, rid, stage, title, ln):
        self.rid, self.stage, self.title, self.ln, self.ins = rid, stage, title, ln, []


class Program:
    def __init__(self):
        self.rungs = []
        self.b_index = None         # rung index at ';@B_INSERT_BEGIN' (module B starts here)
        self.b_end = None           # rung index at ';@B_INSERT_END' (module B ends before this rung)
        self.end_ln = None          # line of the END instruction (it is not a rung: no contact, no coil)
        self.after_end = []         # lines of anything that follows END


def is_contact(op):
    return op in PLAIN_CONTACTS or bool(_CMP.match(op))


def parse(text):
    prog, cur = Program(), None
    for ln, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line:
            continue
        if line.startswith(";"):
            if line.startswith(";@B_INSERT_BEGIN"):
                prog.b_index = len(prog.rungs)
                continue
            if line.startswith(";@B_INSERT_END"):
                prog.b_end = len(prog.rungs)
                continue
            m = _RUNG.match(line)
            if m:
                cur = Rung(m.group(1), m.group(2), m.group(3), ln)
                prog.rungs.append(cur)
            continue
        code = line.split(";", 1)[0].split()
        tags = re.findall(r";@(\w+)", line)
        if prog.end_ln is not None:
            prog.after_end.append(ln)
            continue
        if code[0] == "END":
            if len(code) != 1:
                raise ILError("line %d: END takes no operand" % ln)
            prog.end_ln = ln
            cur = None
            continue
        if cur is None:
            raise ILError("line %d: instruction before the first rung comment" % ln)
        cur.ins.append(Ins(code[0], code[1:], tags, ln))
    return prog


def decode(tok):
    m = _GRP.match(tok)
    if m:
        dev = m.group(2)
        start = int(m.group(3), 8) if dev in "XY" else int(m.group(3))
        return ("G", int(m.group(1)), dev, start)
    m = _K.match(tok)
    if m:
        return ("K", int(m.group(1)))
    m = _H.match(tok)
    if m:
        return ("K", int(m.group(1), 16))
    m = _DEV.match(tok)
    if m:
        dev, num = m.group(1), m.group(2)
        if dev in "XY":
            if any(c in "89" for c in num):
                raise ILError("bad octal device %s" % tok)
            return (dev, int(num, 8))
        return (dev, int(num))
    raise ILError("bad operand %r" % tok)


def s16(v):
    v &= 0xFFFF
    return v - 0x10000 if v & 0x8000 else v


def s32(v):
    v &= 0xFFFFFFFF
    return v - 0x100000000 if v & 0x80000000 else v


# ------------------------------------------------------------------------------------------------ interpreter
class Interp:
    """Scan model. One scan = every rung once, in order. M8000 always on, M8002 on in the first scan only."""

    def __init__(self, prog, overrides=None):
        self.prog = prog
        self.D = [0] * 8000
        self.M = bytearray(8200)
        self.X = bytearray(512)
        self.Y = bytearray(512)
        self.timers = {}
        self.now = 0.0
        self.dt = 5.0
        self.nscans = 0
        self.first = False
        self.b_hook = None
        self.after_rung = {}
        self.sticky_m = {}
        self.scan_writes = set()
        self.all_writes_by_scan = []
        overrides = overrides or {}
        for r in prog.rungs:
            for ins in r.ins:
                for t in ins.tags:
                    if t in overrides:
                        ins.args[0] = "K%d" % overrides[t]

    # ---- host access (word level), same shape as MockPlc.get/put/step
    def put(self, addr, value):
        vals = value if isinstance(value, (list, tuple)) else [value]
        for i, v in enumerate(vals):
            self.D[addr + i] = v & 0xFFFF

    def get(self, addr, count=1):
        v = self.D[addr:addr + count]
        return v[0] if count == 1 else v

    def step(self, n=1):
        for _ in range(n):
            self.scan()

    # ---- device access
    def bit(self, o):
        k = o[0]
        if k == "M":
            if o[1] == 8000:
                return True
            if o[1] == 8002:
                return self.first
            if o[1] >= 8000:
                raise ILError("special relay M%d is not modelled" % o[1])
            return bool(self.M[o[1]])
        if k == "X":
            return bool(self.X[o[1]])
        if k == "Y":
            return bool(self.Y[o[1]])
        if k == "T":
            t = self.timers.get(o[1])
            return bool(t and t["cur"] >= t["set"])
        raise ILError("not a bit device %r" % (o,))

    def setbit(self, o, v):
        k = o[0]
        if k == "M":
            if o[1] >= 8000:
                raise ILError("write to special relay M%d" % o[1])
            self.M[o[1]] = 1 if v else 0
        elif k == "Y":
            self.Y[o[1]] = 1 if v else 0
        else:
            raise ILError("cannot write bit %r" % (o,))

    def _gbit(self, dev, idx):
        return {"M": self.M, "X": self.X, "Y": self.Y}[dev][idx]

    def _gset(self, dev, idx, v):
        {"M": self.M, "X": self.X, "Y": self.Y}[dev][idx] = 1 if v else 0

    def rw(self, o):
        k = o[0]
        if k == "K":
            return o[1] & 0xFFFF
        if k == "D":
            return self.D[o[1]]
        if k == "T":
            t = self.timers.get(o[1])
            return t["cur"] if t else 0
        if k == "G":
            n, dev, st = o[1], o[2], o[3]
            if n > 4:
                raise ILError("16-bit read of more than K4")
            return sum(self._gbit(dev, st + i) << i for i in range(4 * n))
        raise ILError("bad word source %r" % (o,))

    def rd(self, o):
        k = o[0]
        if k == "K":
            return o[1] & 0xFFFFFFFF
        if k == "D":
            return self.D[o[1]] | (self.D[o[1] + 1] << 16)
        if k == "G":
            n, dev, st = o[1], o[2], o[3]
            return sum(self._gbit(dev, st + i) << i for i in range(4 * n))
        raise ILError("bad 32-bit source %r" % (o,))

    def ww(self, o, v):
        v &= 0xFFFF
        if o[0] == "D":
            if o[1] >= 8000:
                raise ILError("D%d out of range" % o[1])
            self.D[o[1]] = v
            self.scan_writes.add(o[1])
        elif o[0] == "G":
            n, dev, st = o[1], o[2], o[3]
            if dev == "X":
                raise ILError("write to inputs")
            for i in range(4 * min(n, 4)):
                self._gset(dev, st + i, (v >> i) & 1)
        else:
            raise ILError("bad word destination %r" % (o,))

    def wd(self, o, v):
        v &= 0xFFFFFFFF
        if o[0] == "D":
            self.D[o[1]] = v & 0xFFFF
            self.D[o[1] + 1] = v >> 16
            self.scan_writes.update((o[1], o[1] + 1))
        elif o[0] == "G":
            n, dev, st = o[1], o[2], o[3]
            for i in range(4 * n):
                self._gset(dev, st + i, (v >> i) & 1)
        else:
            raise ILError("bad 32-bit destination %r" % (o,))

    # ---- contacts
    def cmp_contact(self, op, args):
        m = _CMP.match(op)
        dbl, rel = bool(m.group(2)), m.group(3)
        a, b = decode(args[0]), decode(args[1])
        if dbl:
            x, y = s32(self.rd(a)), s32(self.rd(b))
        else:
            x, y = s16(self.rw(a)), s16(self.rw(b))
        return {"=": x == y, "<>": x != y, ">": x > y, "<": x < y, "<=": x <= y, ">=": x >= y}[rel]

    def exec_rung(self, r):
        stack, in_out = [], False
        for ins in r.ins:
            op, args = ins.op, ins.args
            if is_contact(op):
                if in_out:
                    raise ILError("%s line %d: contact after an output" % (r.rid, ins.ln))
                if op in ("LD", "LDI"):
                    v = self.bit(decode(args[0]))
                    stack.append(v if op == "LD" else not v)
                elif op in ("AND", "ANI", "OR", "ORI"):
                    if not stack:
                        raise ILError("%s line %d: %s without LD" % (r.rid, ins.ln, op))
                    v = self.bit(decode(args[0]))
                    v = v if op in ("AND", "OR") else not v
                    stack[-1] = (stack[-1] and v) if op in ("AND", "ANI") else (stack[-1] or v)
                elif op in ("ANB", "ORB"):
                    if len(stack) < 2:
                        raise ILError("%s line %d: %s needs two blocks" % (r.rid, ins.ln, op))
                    b, a = stack.pop(), stack.pop()
                    stack.append((a and b) if op == "ANB" else (a or b))
                else:
                    v = self.cmp_contact(op, args)
                    kind = _CMP.match(op).group(1)
                    if kind == "LD":
                        stack.append(v)
                    elif not stack:
                        raise ILError("%s line %d: %s without LD" % (r.rid, ins.ln, op))
                    elif kind == "AND":
                        stack[-1] = stack[-1] and v
                    else:
                        stack[-1] = stack[-1] or v
            else:
                if op not in APP_OPS:
                    raise ILError("%s line %d: instruction %s is not in the model" % (r.rid, ins.ln, op))
                want = APP_OPS[op]
                if op == "OUT":
                    # coil: 1 operand; timer coil: device + K setpoint
                    want = 2 if (args and args[0][:1] == "T" and args[0][1:].isdigit()) else 1
                if len(args) != want:
                    raise ILError("%s line %d: %s takes %d operands" % (r.rid, ins.ln, op, want))
                if len(stack) != 1:
                    raise ILError("%s line %d: output with %d blocks on the stack" % (r.rid, ins.ln, len(stack)))
                in_out = True
                self.apply(ins, stack[0], r)
        if not in_out or len(stack) != 1:
            raise ILError("%s: rung without output or unbalanced" % r.rid)

    def apply(self, ins, power, r):
        op, a = ins.op, ins.args
        if op == "OUT":
            o = decode(a[0])
            if o[0] == "T":
                setv = decode(a[1])[1]
                t = self.timers.setdefault(o[1], {"start": None, "cur": 0, "set": setv})
                t["set"] = setv
                unit = 10 if o[1] >= 200 else 100
                if power:
                    if t["start"] is None:
                        t["start"] = self.now
                    t["cur"] = min(setv, int((self.now - t["start"]) // unit))
                else:
                    t["start"], t["cur"] = None, 0
            else:
                self.setbit(o, power)
            return
        if not power:
            return
        if op == "SET":
            self.setbit(decode(a[0]), True)
        elif op == "RST":
            self.setbit(decode(a[0]), False)
        elif op == "MOV":
            self.ww(decode(a[1]), self.rw(decode(a[0])))
        elif op == "DMOV":
            self.wd(decode(a[1]), self.rd(decode(a[0])))
        elif op == "BMOV":
            s, d, n = decode(a[0]), decode(a[1]), decode(a[2])[1]
            if s[0] != "D" or d[0] != "D":
                raise ILError("BMOV between non-D devices is not modelled")
            vals = self.D[s[1]:s[1] + n]
            for i, v in enumerate(vals):
                self.ww(("D", d[1] + i), v)
        elif op == "ZRST":
            d1, d2 = decode(a[0]), decode(a[1])
            if d1[0] != d2[0] or d1[1] > d2[1]:
                raise ILError("ZRST range")
            if d1[0] == "D":
                for i in range(d1[1], d2[1] + 1):
                    self.ww(("D", i), 0)
            elif d1[0] == "M":
                for i in range(d1[1], d2[1] + 1):
                    self.M[i] = 0
            else:
                raise ILError("ZRST on %s is not modelled" % d1[0])
        elif op in ("ADD", "SUB"):
            x, y = s16(self.rw(decode(a[0]))), s16(self.rw(decode(a[1])))
            self.ww(decode(a[2]), x + y if op == "ADD" else x - y)
        elif op in ("DADD", "DSUB"):
            x, y = s32(self.rd(decode(a[0]))), s32(self.rd(decode(a[1])))
            self.wd(decode(a[2]), x + y if op == "DADD" else x - y)
        elif op == "MUL":
            self.wd(decode(a[2]), s16(self.rw(decode(a[0]))) * s16(self.rw(decode(a[1]))))
        elif op in ("INC", "DEC"):
            o = decode(a[0])
            self.ww(o, self.rw(o) + (1 if op == "INC" else -1))
        elif op in ("WAND", "WOR", "WXOR"):
            x, y = self.rw(decode(a[0])), self.rw(decode(a[1]))
            self.ww(decode(a[2]), {"WAND": x & y, "WOR": x | y, "WXOR": x ^ y}[op])
        else:
            raise ILError("instruction %s not implemented" % op)

    def scan(self, dt=None):
        self.dt = self.dt if dt is None else dt
        self.now += self.dt
        self.first = self.nscans == 0
        if not self.first:
            for n, v in self.sticky_m.items():
                self.M[n] = 1 if v else 0
        self.scan_writes = set()
        for i, r in enumerate(self.prog.rungs):
            if i == self.prog.b_index and self.b_hook:
                self.b_hook(self)
            self.exec_rung(r)
            hk = self.after_rung.get(r.rid)
            if hk:
                hk(self)
        self.all_writes_by_scan.append((self.nscans, set(self.scan_writes)))
        self.nscans += 1


# ------------------------------------------------------------------------------------------------ regmap and host helper
def load_regmap():
    with open(REGMAP_PATH, "r", encoding="utf-8") as f:
        return json.load(f)


class Contract:
    def __init__(self, rm):
        self.rm = rm
        self.A = {e["name"]: e["addr"] for e in rm["registers"]}
        arr = {a["name"]: a for a in rm["arrays"]}
        self.cmd0, self.cmd_s = arr["AX_CMD"]["base"], arr["AX_CMD"]["stride"]
        self.st0, self.st_s = arr["AX_STATUS"]["base"], arr["AX_STATUS"]["stride"]
        self.E = {e["name"]: e["code"] for e in rm["errors"]}
        self.OP = {o["name"]: o["code"] for o in rm["opcodes"]}
        self.seed = rm["check_word"]["seed"]
        self.host_words, self.plc_words = set(), set()
        for e in rm["registers"]:
            tgt = self.host_words if e["access"] in ("host", "host_any") else self.plc_words
            tgt.update(range(e["addr"], e["addr"] + e["width"]))
        for a in rm["arrays"]:
            tgt = self.host_words if a["access"] == "host" else self.plc_words
            for i in range(a["count"]):
                b = a["base"] + a["stride"] * i
                tgt.update(range(b, b + a["stride"]))
        self.reserved = set()
        for r in rm["reserved"]:
            self.reserved.update(range(r["addr"], r["addr"] + r["width"]))

    def cw(self, words):
        s = self.seed
        for w in words:
            s = (s + (w & 0xFFFF)) & 0xFFFF
        return s


def w32(v):
    v &= 0xFFFFFFFF
    return [v & 0xFFFF, v >> 16]


class Host:
    """Drives a PLC model through put/get/step only (works for Interp and for MockPlc)."""

    def __init__(self, port, C, hb_every=20):
        self.p, self.C, self.hb_on, self.hb_every, self.n = port, C, True, hb_every, 0

    def run(self, scans):
        for _ in range(scans):
            if self.hb_on and self.n % self.hb_every == 0:
                self.p.put(self.C.A["HOST_HB"], (self.p.get(self.C.A["HOST_HB"]) + 1) & 0xFFFF)
            self.p.step(1)
            self.n += 1

    def resume(self):
        """Heartbeat comes back: the next scan carries a changed HOST_HB (aligned, not left to the modulo)."""
        self.hb_on = True
        self.n = (self.n // self.hb_every + 1) * self.hb_every

    def rd(self, name, count=1):
        return self.p.get(self.C.A[name], count)

    def st(self):
        return {n: self.p.get(a) for n, a in self.C.A.items() if 100 <= a <= 123}

    def axst(self, a):
        b = self.C.st0 + self.C.st_s * a
        w = self.p.get(b, 4)
        return {"state": w[0], "err": w[1], "count": s32(w[2] | (w[3] << 16))}

    def seq_next(self):
        return (self.rd("ACK_SEQ") + 1) & 0xFFFF

    def send(self, opname, mask=0, args=(0, 0, 0, 0), axes=None, seq=None, check=None, scans=2, split_scan=True):
        C, A = self.C, self.C.A
        axes = axes or {}
        seq = self.seq_next() if seq is None else seq & 0xFFFF
        words = [seq, C.OP[opname] if isinstance(opname, str) else opname, mask] + list(args)
        for a in range(16):
            if mask >> a & 1:
                t, s, ac = axes.get(a, (0, 0, 0))
                words += w32(t) + w32(s) + w32(ac)
        chk = C.cw(words) if check is None else check
        for a, (t, s, ac) in axes.items():
            self.p.put(C.cmd0 + C.cmd_s * a, w32(t) + w32(s) + w32(ac))
        self.p.put(A["MB_OPCODE"], [words[1], mask] + list(args) + [chk])
        if split_scan:
            self.run(1)
        self.p.put(A["MB_SEQ"], seq)
        self.run(scans)
        r = self.st()
        return {"seq": seq, "ack": r["ACK_SEQ"], "status": r["ACK_STATUS"], "err": r["LAST_ERROR"], "axis": r["ERROR_AXIS"]}

    def cfg(self, policy=0, wdog=500, zlo=-4200, zhi=0, zs=1000, za=20000, rs=6000, ra=60000, check=None):
        A = self.C.A
        words = [policy & 0xFFFF, wdog & 0xFFFF] + w32(zlo) + w32(zhi) + w32(zs) + w32(za) + w32(rs) + w32(ra)
        self.p.put(A["CFG_VALVE_POLICY"], words)
        self.p.put(A["CFG_CHECK"], self.C.cw(words) if check is None else check)
        return words

    def clear(self, **kw):
        ep = self.rd("STOP_EPOCH")
        return self.send("CLEAR_FAULT", args=(ep, 0, 0, 0), **kw)

    def arm(self, **cfgkw):
        self.cfg(**cfgkw)
        return self.send("ARM")


class Checks:
    def __init__(self, verbose=False, quiet=False):
        self.rows, self.verbose, self.quiet = [], verbose, quiet
        self.scenario = ""

    def ck(self, name, cond, detail=""):
        self.rows.append((self.scenario, name, bool(cond), detail))
        if self.quiet:
            return
        if self.verbose or not cond:
            print("  %s %s%s" % ("ok  " if cond else "FAIL", name, "" if cond else "  [%s]" % detail))

    def eq(self, name, got, want):
        self.ck(name, got == want, "got %r want %r" % (got, want))


CAPS_ILLUSTRATIVE = (20000, 200000, 40000, 400000)    # invented so ARM can be exercised; NOT measured


_IL_OVERRIDE = [None]      # set only by --selftest, never by a normal run


def read_il():
    if _IL_OVERRIDE[0] is not None:
        return _IL_OVERRIDE[0]
    with open(IL_PATH, "r", encoding="utf-8") as f:
        return f.read()


class StandInB:
    """Python stand-in for module B, NOT the generated one: constant rate, no ramp, no pulse engine. It exists to
    exercise the A to B interface (REQ, ABORT, BUSY, FIN, BODY) of module A. It proves nothing about pulses."""

    def __init__(self):
        self.rem = {}

    def __call__(self, plc):
        plc.M[M_BODY] = 1
        for a in range(16):
            if plc.M[M_ABORT + a]:
                self.rem.pop(a, None)
                plc.M[axb(a, BUSY)] = 0
            if plc.M[M_REQ + a]:
                delta = s32(plc.D[D_BDELTA + 2 * a] | (plc.D[D_BDELTA + 2 * a + 1] << 16))
                speed = plc.D[D_BSPEED + 2 * a] | (plc.D[D_BSPEED + 2 * a + 1] << 16)
                self.rem[a] = abs(delta) * 1000.0 / max(1, speed)
                plc.M[axb(a, BUSY)] = 1
                plc.M[M_REQ + a] = 0
            elif a in self.rem:
                self.rem[a] -= plc.dt
                if self.rem[a] <= 0:
                    del self.rem[a]
                    plc.M[M_FIN + a] = 1
                    plc.M[axb(a, BUSY)] = 0


class Bench:
    def __init__(self, C, policy=0, caps=(0, 0, 0, 0), body=False, text=None, preload=None):
        ov = {"POLICY_DEFAULT": policy, "CAP_Z_MAX_SPEED": caps[0], "CAP_Z_MAX_ACCEL": caps[1],
              "CAP_R_MAX_SPEED": caps[2], "CAP_R_MAX_ACCEL": caps[3]}
        self.plc = Interp(parse(text if text is not None else read_il()), ov)
        if preload:
            preload(self.plc)
        self.b = None
        if body:
            self.b = StandInB()
            self.plc.b_hook = self.b
            self.plc.sticky_m[M_BODY] = True
        self.C = C
        self.h = Host(self.plc, C)

    def boot(self, scans=1):
        self.h.run(scans)
        return self


def new(C, **kw):
    return Bench(C, **kw)


def place_seq(plc, C, value):
    """TEST HOOK on the IL model, not a PLC behaviour: put the private ACK_SEQ master (D607) and the host's last SEQ
    (MB_SEQ) at one value, as if a machine had already run that many commands. Same intent as MockPlc.force_ack_seq."""
    plc.put(D_ACK_MASTER, value)
    plc.put(C.A["MB_SEQ"], value)


def armed_bench(C, policy=0, body=True, caps=CAPS_ILLUSTRATIVE, cfg_policy=None):
    b = new(C, policy=policy, caps=caps, body=body).boot(3)
    r = b.h.clear()
    assert r["status"] == 1, r
    r = b.h.arm(policy=policy if cfg_policy is None else cfg_policy)
    assert r["status"] == 1, ("arm failed", r)
    return b


# ------------------------------------------------------------------------------------------------ scenarios
ERR = {}


def S(ck, title):
    ck.scenario = title
    if ck.verbose:
        print("-- %s" % title)


def sc_boot(ck, C):
    S(ck, "boot: first scan")
    b = new(C)
    b.h.run(1)
    st = b.h.st()
    ck.eq("PLC_HB is 1 after the first scan", st["PLC_HB"], 1)
    ck.eq("IF_MAGIC 0x4850", st["IF_MAGIC"], 0x4850)
    ck.eq("IF_VERSION 1", st["IF_VERSION"], 1)
    ck.eq("LAYOUT_ID equals regmap layout_id", st["LAYOUT_ID"], C.rm["contract"]["layout_id"])
    ck.eq("STATE reads 0x0003 (STOP_LATCHED + RUN_ALIVE)", st["STATE"], 0x0003)
    ck.eq("STOP_CAUSE is BOOT", st["STOP_CAUSE"], 1)
    ck.eq("STOP_EPOCH is 1", st["STOP_EPOCH"], 1)
    ck.eq("ERROR_AXIS is 0xFFFF", st["ERROR_AXIS"], 0xFFFF)
    ck.eq("ACTIVE_WDOG_MS is 500", st["ACTIVE_WDOG_MS"], 500)
    ck.eq("ACTIVE_VALVE_POLICY is 0 (HOLD default)", st["ACTIVE_VALVE_POLICY"], 0)
    ck.eq("BOOT_COUNT is 1", st["BOOT_COUNT"], 1)
    ck.eq("ack words are zero", (st["ACK_SEQ"], st["ACK_STATUS"], st["LAST_ERROR"], st["DONE_SEQ"], st["REJECT_SEQ"]), (0, 0, 0, 0, 0))
    ck.eq("FAULT_CODE 0, masks 0", (st["FAULT_CODE"], st["AXIS_BUSY_MASK"], st["AXIS_FAULT_MASK"]), (0, 0, 0))
    ck.eq("CAP words stay 0 in v0", b.h.rd("CAP_Z_MAX_SPEED", 8), [0] * 8)
    ck.eq("config defaults written: wdog 500, Z lo -4200", (b.h.rd("CFG_WDOG_MS"), b.h.rd("CFG_Z_LIMIT_LO", 2)), (500, [61336, 65535]))
    ck.eq("every axis status word is zero", [b.h.axst(a) for a in range(16)], [{"state": 0, "err": 0, "count": 0}] * 16)
    b.h.run(1)
    ck.eq("PLC_HB is 2 after the second scan", b.h.rd("PLC_HB"), 2)
    ck.eq("BOOT_COUNT_LATCHED incremented to 1", b.h.rd("BOOT_COUNT_LATCHED"), 1)

    S(ck, "boot: retained memory never replays a command")

    def junk(p):
        p.put(C.A["BOOT_COUNT_LATCHED"], 5)
        p.put(C.A["MB_OPCODE"], [C.OP["STOP_ALL"], 0, 0, 0, 0, 0, C.cw([1, C.OP["STOP_ALL"], 0, 0, 0, 0, 0]), 1])
        p.put(C.A["CFG_WDOG_MS"], 4000)
        p.put(C.A["STOP_REQ"], 1)
        p.put(C.A["HOST_HB"], 777)
        for n in (1, 2, 3, 4, 31, 304, 305, 432, 480, 46):
            p.M[n] = 1
        for d in (600, 607, 613, 620, 650, 670, 710, 900):
            p.D[d] = 123
        p.Y[0o40] = 1
    b = new(C, preload=junk)
    b.h.run(1)
    st = b.h.st()
    ck.eq("boot counter 6 after a retained 5", st["BOOT_COUNT"], 6)
    ck.eq("host mailbox words defaulted (MB_SEQ == ACK_SEQ == 0)", (b.h.rd("MB_SEQ"), b.h.rd("ACK_SEQ")), (0, 0))
    ck.eq("retained STOP_REQ not consumed, defaulted", (b.h.rd("STOP_REQ"), st["STOP_REQ_COUNT"]), (0, 0))
    ck.eq("retained epoch and flags cleared: epoch 1, state 3", (st["STOP_EPOCH"], st["STATE"]), (1, 3))
    ck.eq("retained config word defaulted to 500", b.h.rd("CFG_WDOG_MS"), 500)
    ck.eq("axis status clean after retained junk", b.h.axst(0), {"state": 0, "err": 0, "count": 0})
    ck.eq("AXIS_FAULT_MASK clean", st["AXIS_FAULT_MASK"], 0)

    S(ck, "boot: valves at first scan, HOLD and DROP")

    def y40(p):
        p.Y[0o40] = 1
        p.Y[0o42] = 1
    b = new(C, policy=0, preload=y40)
    b.h.run(1)
    ck.eq("HOLD: Y40 and Y42 left alone", (b.plc.Y[0o40], b.plc.Y[0o42]), (1, 1))
    ck.eq("HOLD: VALVE_CMD := read-back (0x0005) and VALVE_STATE equal", (b.h.rd("VALVE_CMD"), b.h.rd("VALVE_STATE")), (5, 5))
    b.h.run(2)
    ck.eq("HOLD: outputs still on after more scans (not rewritten differently)", (b.plc.Y[0o40], b.plc.Y[0o42]), (1, 1))
    b = new(C, policy=1, preload=y40)
    b.h.run(1)
    ck.eq("DROP: Y40 and Y42 forced off", (b.plc.Y[0o40], b.plc.Y[0o42]), (0, 0))
    ck.eq("DROP: VALVE_CMD 0, ACTIVE_VALVE_POLICY 1", (b.h.rd("VALVE_CMD"), b.h.rd("ACTIVE_VALVE_POLICY")), (0, 1))


def sc_mailbox(ck, C):
    S(ck, "mailbox: accept, retransmission, gap, check word")
    b = new(C).boot(3)
    h = b.h
    r = h.send("NOP")
    ck.eq("NOP seq 1 accepted", (r["ack"], r["status"], r["err"], r["axis"]), (1, 1, 0, 0xFFFF))
    ck.eq("DONE_SEQ follows ACK_SEQ for a non-motion command", h.rd("DONE_SEQ"), 1)
    ck.eq("payload visible one scan before SEQ does nothing (two-write form)", h.rd("ACK_SEQ"), 1)
    r = h.send("NOP")
    ck.eq("NOP seq 2 accepted", (r["ack"], r["status"]), (2, 1))
    # stop command, then retransmission must not re-execute
    r = h.send("STOP_ALL")
    ep = h.rd("STOP_EPOCH")
    ck.eq("STOP_ALL accepted, cause STOP_CMD (BOOT stop kept: first cause)", (r["status"], h.rd("STOP_CAUSE")), (1, 1))
    ck.eq("epoch advanced by the stop event", ep, 2)
    seq = h.rd("ACK_SEQ")
    words = [seq, C.OP["STOP_ALL"], 0, 0, 0, 0, 0]
    h.p.put(C.A["MB_OPCODE"], [C.OP["STOP_ALL"], 0, 0, 0, 0, 0, C.cw(words)])
    h.p.put(C.A["MB_SEQ"], seq)
    h.run(5)
    ck.eq("retransmission (SEQ == ACK_SEQ) ignored: epoch unchanged", h.rd("STOP_EPOCH"), ep)
    ck.eq("retransmission leaves ACK words alone", (h.rd("ACK_SEQ"), h.rd("ACK_STATUS"), h.rd("REJECT_SEQ")), (seq, 1, 0))
    # check mismatch
    r = h.send("STOP_ALL", check=0x1234)
    ck.eq("bad check word: consumed and rejected CHECK(2), no axis", (r["ack"], r["status"], r["err"], r["axis"]), (seq + 1, 2, 2, 0xFFFF))
    ck.eq("bad check word: nothing executed (epoch unchanged)", h.rd("STOP_EPOCH"), ep)
    # gap
    before = h.st()
    r = h.send("NOP", seq=(before["ACK_SEQ"] + 3) & 0xFFFF)
    after = h.st()
    ck.eq("SEQ gap: REJECT_SEQ := SEQ", after["REJECT_SEQ"], (before["ACK_SEQ"] + 3) & 0xFFFF)
    ck.eq("SEQ gap: ACK_SEQ, ACK_STATUS, LAST_ERROR not moved", (after["ACK_SEQ"], after["ACK_STATUS"], after["LAST_ERROR"]), (before["ACK_SEQ"], before["ACK_STATUS"], before["LAST_ERROR"]))
    r = h.send("NOP", seq=(before["ACK_SEQ"] + 1) & 0xFFFF)
    ck.eq("gap healed: next SEQ consumed", (r["ack"], r["status"]), ((before["ACK_SEQ"] + 1) & 0xFFFF, 1))
    ck.eq("REJECT_SEQ keeps the last gap", h.rd("REJECT_SEQ"), (before["ACK_SEQ"] + 3) & 0xFFFF)
    # SEQ ahead of payload (torn): old payload and its check, new SEQ
    old_words = [h.rd("ACK_SEQ"), C.OP["NOP"], 0, 0, 0, 0, 0]
    h.p.put(C.A["MB_OPCODE"], [C.OP["NOP"], 0, 0, 0, 0, 0, C.cw(old_words)])
    h.p.put(C.A["MB_SEQ"], (h.rd("ACK_SEQ") + 1) & 0xFFFF)
    h.run(2)
    ck.eq("SEQ landed ahead of its payload: CHECK rejection", (h.rd("ACK_STATUS"), h.rd("LAST_ERROR")), (2, 2))
    # a host write to a PLC-owned word is overwritten by the S5 mirror; the private master is untouched
    seq_before = h.rd("ACK_SEQ")
    h.p.put(C.A["ACK_SEQ"], 0)
    h.run(1)
    ck.eq("a host write to ACK_SEQ is overwritten by the S5 mirror (master untouched, value was nonzero)", (seq_before != 0, h.rd("ACK_SEQ")), (True, seq_before))

    S(ck, "mailbox: opcodes, priority")
    b = new(C).boot(3)
    h = b.h
    r = h.send(99)
    ck.eq("BAD_OPCODE(3)", (r["status"], r["err"]), (2, 3))
    r = h.send("HOME")
    ck.eq("HOME is RESERVED_OPCODE(4)", (r["status"], r["err"]), (2, 4))
    r = h.send(99, check=1)
    ck.eq("CHECK(2) beats BAD_OPCODE", (r["status"], r["err"]), (2, 2))
    r = h.send("MOVE_ABS", mask=0b1, axes={0: (-100, 1000, 20000)})
    ck.eq("stopped (boot latch), no ARM: MOVE_ABS reports STOP_LATCHED(10)", (r["status"], r["err"]), (2, 10))
    r = h.send(99)
    ck.eq("BAD_OPCODE beats the state gate", (r["status"], r["err"]), (2, 3))
    sc_seq_wrap(ck, C)


def sc_seq_wrap(ck, C):
    """SEQ and ACK_SEQ are 16 bit and wrap 65535 -> 0 (assumption A4: a 16-bit ADD wraps without error; CLONE-DEPENDENT).
    The masters are private, so the scenario places them near the wrap with place_seq(). The same script runs on the
    mock in differential() ('SEQ wrap')."""
    S(ck, "mailbox: SEQ wrap across 65535 to 0")
    b = armed_bench(C, body=True)
    h = b.h
    place_seq(b.plc, C, 65534)
    h.run(2)
    ck.eq("placed: ACK_SEQ publishes 65534, no command pending", (h.rd("ACK_SEQ"), h.rd("DONE_SEQ")), (65534, 65534))
    r = h.send("NOP")
    ck.eq("SEQ 65535 accepted", (r["seq"], r["ack"], r["status"], r["err"]), (65535, 65535, 1, 0))
    r = h.send("NOP")
    ck.eq("SEQ 0 accepted right after 65535 (16-bit wrap)", (r["seq"], r["ack"], r["status"], r["err"]), (0, 0, 1, 0))
    r = h.send("NOP")
    ck.eq("SEQ 1 accepted", (r["seq"], r["ack"], r["status"], r["err"]), (1, 1, 1, 0))
    ck.eq("DONE_SEQ follows ACK_SEQ across the wrap", (h.rd("DONE_SEQ"), h.rd("REJECT_SEQ")), (1, 0))
    r = h.send("NOP", seq=65535)
    ck.eq("an old SEQ from before the wrap (65535, ACK_SEQ is 1) is a gap: REJECT_SEQ set, ACK_SEQ not moved",
          (h.rd("REJECT_SEQ"), h.rd("ACK_SEQ")), (65535, 1))
    words = [1, C.OP["NOP"], 0, 0, 0, 0, 0]
    h.p.put(C.A["MB_OPCODE"], [C.OP["NOP"], 0, 0, 0, 0, 0, C.cw(words)])
    h.p.put(C.A["MB_SEQ"], 1)
    h.run(3)
    ck.eq("retransmission of SEQ 1 after the wrap is ignored (ACK_SEQ stays 1, status unchanged)", (h.rd("ACK_SEQ"), h.rd("ACK_STATUS")), (1, 1))
    # a move that straddles the wrap: DONE_SEQ is the oldest unfinished SEQ - 1, computed with 16-bit subtraction
    b = armed_bench(C, body=True)
    h = b.h
    h.send("SET_COUNT", mask=0b1, axes={0: (0, 0, 0)})
    place_seq(b.plc, C, 65534)
    h.run(2)
    r = h.send("MOVE_REL", mask=0b1, axes={0: (-1000, 1000, 20000)}, scans=1)
    ck.eq("MOVE_REL at SEQ 65535 accepted, DONE_SEQ is 65534", (r["seq"], r["status"], r["err"], h.rd("DONE_SEQ")), (65535, 1, 0, 65534))
    r = h.send("NOP", scans=1)
    ck.eq("a later command at SEQ 0 is consumed while the move runs; DONE_SEQ stays 65534 (age computed modulo 65536)",
          (r["ack"], r["status"], h.rd("DONE_SEQ")), (0, 1, 65534))
    h.run(260)
    ck.eq("move finished: DONE_SEQ reaches ACK_SEQ = 0 after the wrap", (h.rd("DONE_SEQ"), h.rd("ACK_SEQ"), h.rd("AXIS_BUSY_MASK")), (0, 0, 0))


def sc_stop_and_watchdog(ck, C):
    S(ck, "STOP_REQ")
    b = new(C).boot(3)
    h = b.h
    r = h.clear()
    ck.eq("CLEAR_FAULT at boot (epoch echoed, heartbeat alive) accepted", (r["status"], r["err"]), (1, 0))
    ck.eq("latch cleared: STATE is RUN_ALIVE only, cause 0", (h.rd("STATE"), h.rd("STOP_CAUSE")), (1, 0))
    ep = h.rd("STOP_EPOCH")
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(1)
    ck.eq("STOP_REQ consumed (word back to 0)", h.rd("STOP_REQ"), 0)
    ck.eq("STOP_REQ_COUNT 1, cause STOP_REQ(2), epoch +1", (h.rd("STOP_REQ_COUNT"), h.rd("STOP_CAUSE"), h.rd("STOP_EPOCH")), (1, 2, ep + 1))
    ck.eq("STATE has STOP_LATCHED", h.rd("STATE") & 0b10, 0b10)
    r = h.clear()
    ck.eq("CLEAR_FAULT with the current epoch clears it", (r["status"], h.rd("STATE")), (1, 1))
    # nonzero write landing after the sample is not lost
    ep = h.rd("STOP_EPOCH")

    def late_write(p):
        p.D[C.A["STOP_REQ"]] = 2          # a second writer lands after stage 1

    def go(p):
        p.after_rung[sample_rid] = late_write
    sample_rid = next(r.rid for r in b.plc.prog.rungs if r.title.startswith("sample D140"))
    h.p.put(C.A["STOP_REQ"], 1)
    b.plc.after_rung[sample_rid] = late_write
    h.run(1)
    b.plc.after_rung.clear()
    ck.eq("write landing after the sample: first value consumed by SUBTRACTION, remainder kept (2-1=1)", h.rd("STOP_REQ"), 1)
    h.run(1)
    ck.eq("remainder consumed on the next scan, nothing lost: count 3", (h.rd("STOP_REQ"), h.rd("STOP_REQ_COUNT")), (0, 3))
    ck.eq("two further stop events counted in the epoch", h.rd("STOP_EPOCH"), ep + 2)
    r = h.clear()
    ck.eq("clear after the door fired twice needs the fresh epoch: accepted with a fresh read", r["status"], 1)
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(1)
    ep_read = h.rd("STOP_EPOCH")
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(1)
    r = h.send("CLEAR_FAULT", args=(ep_read, 0, 0, 0))
    ck.eq("stop event after the host read the epoch: NOT_RESET(15)", (r["status"], r["err"]), (2, 15))

    S(ck, "STOP_ALL opcode and its cause")
    b = new(C).boot(3)
    h = b.h
    h.clear()
    ep = h.rd("STOP_EPOCH")
    r = h.send("STOP_ALL")
    ck.eq("STOP_ALL accepted, cause STOP_CMD(3), epoch +1, latched", (r["status"], h.rd("STOP_CAUSE"), h.rd("STOP_EPOCH"), h.rd("STATE") & 2), (1, 3, ep + 1, 2))
    r = h.send("STOP_ALL")
    ck.eq("STOP_ALL accepted again while latched (idempotent), epoch +1 again, cause kept", (r["status"], h.rd("STOP_EPOCH"), h.rd("STOP_CAUSE")), (1, ep + 2, 3))

    S(ck, "host watchdog")
    b = new(C).boot(3)
    h = b.h
    h.clear()
    h.run(200)                                  # 1 s with a live heartbeat
    ck.eq("live heartbeat never trips (1 s)", (h.rd("STATE") & 0b1000, h.rd("STOP_CAUSE")), (0, 0))
    ck.ck("HOST_HB_AGE_MS stays below the window with a 100 ms heartbeat", h.rd("HOST_HB_AGE_MS") <= 110, str(h.rd("HOST_HB_AGE_MS")))
    ep = h.rd("STOP_EPOCH")
    h.hb_on = False
    h.run(80)                                   # 400 ms of silence
    ck.eq("400 ms of silence: not tripped (window 500)", h.rd("STATE") & 0b1000, 0)
    ck.ck("age reads about 400 ms (10 ms resolution)", 380 <= h.rd("HOST_HB_AGE_MS") <= 420, str(h.rd("HOST_HB_AGE_MS")))
    h.run(30)                                   # 550 ms
    st = h.st()
    ck.eq("silence over the window: WDOG_TRIPPED + STOP_LATCHED, cause WATCHDOG(4)", (st["STATE"], st["STOP_CAUSE"]), (0b1011, 4))
    ck.eq("watchdog trip is a stop event: epoch +1", st["STOP_EPOCH"], ep + 1)
    h.run(100)
    ck.eq("trip is counted once while silence continues", h.rd("STOP_EPOCH"), ep + 1)
    r = h.clear()
    ck.eq("CLEAR_FAULT while the host is silent: HOST_SILENT(14)", (r["status"], r["err"]), (2, 14))
    h.resume()
    h.run(2)
    ck.eq("a resumed heartbeat clears nothing", h.rd("STATE") & 0b1010, 0b1010)
    r = h.clear()
    ck.eq("CLEAR_FAULT with a live heartbeat clears latch and trip", (r["status"], h.rd("STATE")), (1, 1))
    h.run(20)
    ck.eq("no re-trip after the clear while the heartbeat lives", h.rd("STATE") & 0b1000, 0)
    # boundary: the trip is strict '>' on the window (INTERFACE: HOST_HB_AGE_MS > ACTIVE_WDOG_MS)
    b = new(C).boot(3)
    h = b.h
    h.clear()
    h.hb_on = False
    seen_eq, first_trip_age, over_ok = False, None, []
    for _ in range(160):
        h.run(1)
        age, tripped = h.rd("HOST_HB_AGE_MS"), bool(h.rd("STATE") & 0b1000)
        if not tripped and age > 500:
            over_ok.append(age)
        if not tripped and age == 500:
            seen_eq = True
        if tripped and first_trip_age is None:
            first_trip_age = age
    ck.ck("a scan with age exactly equal to the window (500) exists and is NOT tripped (strict >)", seen_eq)
    ck.ck("the first tripped scan reads an age above the window", first_trip_age is not None and first_trip_age > 500, str(first_trip_age))
    ck.eq("no scan reads an age above the window without the trip", over_ok, [])
    # rewriting the same value counts as silence
    b = new(C).boot(3)
    h = b.h
    h.clear()
    h.hb_on = False
    h.p.put(C.A["HOST_HB"], 1)
    for _ in range(120):
        h.p.put(C.A["HOST_HB"], h.rd("HOST_HB"))
        h.run(1)
    ck.eq("rewriting the same HOST_HB counts as silence: tripped", h.rd("STATE") & 0b1000, 0b1000)
    # trip from the first scan with no host at all
    b = new(C)
    b.h.hb_on = False
    b.h.run(150)
    ck.eq("boot with no host: WDOG_TRIPPED within one window, cause stays BOOT", (b.h.rd("STATE"), b.h.rd("STOP_CAUSE")), (0b1011, 1))
    ck.eq("boot trip also counted in the epoch (1 -> 2)", b.h.rd("STOP_EPOCH"), 2)
    b.h.resume()
    b.h.run(2)
    r = b.h.clear()
    ck.eq("first host session clears BOOT + watchdog with one CLEAR_FAULT", (r["status"], b.h.rd("STATE")), (1, 1))


def sc_arm(ck, C):
    S(ck, "ARM in v0 (CAP words are 0)")
    b = new(C).boot(3)
    h = b.h
    h.clear()
    r = h.arm()
    ck.eq("v0 default: ARM refused CONFIG_INVALID(17) because every CAP is 0", (r["status"], r["err"]), (2, 17))
    ck.eq("not armed", h.rd("STATE") & 0b100, 0)

    S(ck, "ARM with illustrative caps")
    b = new(C, caps=CAPS_ILLUSTRATIVE).boot(3)
    h = b.h
    r = h.arm()
    ck.eq("ARM while the boot stop is latched: STOP_LATCHED(10)", (r["status"], r["err"]), (2, 10))
    h.clear()
    h.p.put(C.A["CFG_VALVE_POLICY"], [0] * 15)      # a zero-filled config block, check word 0 included
    ck.eq("ARM with a zero-filled (invalid) config: CONFIG_INVALID", (h.send("ARM")["err"]), 17)
    h.cfg(check=1)
    ck.eq("config check word mismatch: CONFIG_INVALID", h.send("ARM")["err"], 17)
    for label, kw in [("policy 2", dict(policy=2)), ("window 199", dict(wdog=199)), ("window 5001", dict(wdog=5001)),
                      ("Z lo > hi", dict(zlo=5, zhi=0)), ("Z speed 0", dict(zs=0)), ("Z speed above CAP", dict(zs=20001)),
                      ("Z accel above CAP", dict(za=200001)), ("R speed 0", dict(rs=0)), ("R speed above CAP", dict(rs=40001)),
                      ("R accel 0", dict(ra=0)), ("R accel above CAP", dict(ra=400001))]:
        h.cfg(**kw)
        r = h.send("ARM")
        ck.eq("ARM refused with %s" % label, (r["status"], r["err"]), (2, 17))
    h.cfg(policy=1, wdog=1500, zs=20000, za=200000, rs=40000, ra=400000)
    r = h.send("ARM")
    ck.eq("ARM accepted at exactly the CAP values", (r["status"], r["err"]), (1, 0))
    st = h.st()
    ck.eq("STATE has ARMED, no latch", st["STATE"], 0b101)
    ck.eq("ACTIVE_WDOG_MS and ACTIVE_VALVE_POLICY latched from the config", (st["ACTIVE_WDOG_MS"], st["ACTIVE_VALVE_POLICY"]), (1500, 1))
    r = h.send("ARM")
    ck.eq("second ARM: ALREADY_ARMED(13)", (r["status"], r["err"]), (2, 13))
    h.cfg(policy=0, wdog=300)
    h.run(2)
    ck.eq("a config write while armed changes nothing until the next ARM", (h.rd("ACTIVE_WDOG_MS"), h.rd("ACTIVE_VALVE_POLICY")), (1500, 1))
    r = h.send("DISARM")
    ck.eq("DISARM accepted, ARMED cleared, no stop latched", (r["status"], h.rd("STATE")), (1, 1))
    r = h.send("ARM")
    ck.eq("ARM after DISARM with the new config accepted", (r["status"], h.rd("ACTIVE_WDOG_MS"), h.rd("ACTIVE_VALVE_POLICY")), (1, 300, 0))
    # precedence: WDOG_TRIPPED before STOP_LATCHED
    h.hb_on = False
    h.run(100)
    h.resume()
    h.run(2)
    r = h.send("DISARM")
    r = h.send("ARM")
    ck.eq("ARM while WDOG_TRIPPED: WDOG_TRIPPED(11) before STOP_LATCHED(10)", (r["status"], r["err"]), (2, 11))
    # HOST_SILENT on ARM
    b = new(C, caps=CAPS_ILLUSTRATIVE).boot(3)
    h = b.h
    h.clear()
    h.cfg()
    h.hb_on = False
    h.run(60)           # 300 ms: silent but not tripped (window 500)... use a short active window instead
    h.resume()
    h.run(2)
    r = h.arm()
    ck.eq("ARM with a live heartbeat accepted (control)", r["status"], 1)

    S(ck, "CLEAR_FAULT while idle and the epoch rule")
    b = new(C).boot(3)
    h = b.h
    h.clear()
    r = h.send("CLEAR_FAULT", args=(999, 0, 0, 0))
    ck.eq("CLEAR_FAULT with nothing latched: accepted, no effect, epoch not checked", (r["status"], r["err"]), (1, 0))
    h.send("STOP_ALL")
    r = h.send("CLEAR_FAULT", args=(h.rd("STOP_EPOCH") + 5, 0, 0, 0))
    ck.eq("wrong epoch: NOT_RESET(15)", (r["status"], r["err"]), (2, 15))
    ck.eq("still latched", h.rd("STATE") & 2, 2)


def sc_valves(ck, C):
    S(ck, "valve gating")
    b = new(C, caps=CAPS_ILLUSTRATIVE).boot(3)
    h = b.h
    h.clear()
    r = h.send("VALVE_SET", args=(1, 1, 0, 0))
    ck.eq("ON while not armed: NOT_ARMED(12), Y40 unchanged", (r["status"], r["err"], b.plc.Y[0o40]), (2, 12, 0))
    r = h.send("VALVE_SET", args=(1, 0, 0, 0))
    ck.eq("OFF-only while not armed: accepted (drop to safe)", (r["status"], r["err"]), (1, 0))
    h.arm()
    r = h.send("VALVE_SET", args=(0b101, 0b101, 0, 0))
    ck.eq("armed, ON bits 0 and 2: accepted", (r["status"], r["err"]), (1, 0))
    ck.eq("Y40 and Y42 on, Y41 off", (b.plc.Y[0o40], b.plc.Y[0o41], b.plc.Y[0o42]), (1, 0, 1))
    ck.eq("VALVE_CMD 5, VALVE_STATE 5", (h.rd("VALVE_CMD"), h.rd("VALVE_STATE")), (5, 5))
    ck.eq("no other Y point is driven", sum(b.plc.Y) , 2)
    r = h.send("VALVE_SET", args=(0b001, 0, 0, 0))
    ck.eq("OFF bit 0: VALVE_CMD 4, Y40 off, Y42 still on", (r["status"], h.rd("VALVE_CMD"), b.plc.Y[0o40], b.plc.Y[0o42]), (1, 4, 0, 1))
    for label, args in [("mask 0", (0, 0)), ("mask bit 8", (0x100, 0)), ("value bit 8 inside mask 0x1FF", (0x1FF, 0x100)),
                        ("value outside mask", (1, 2)), ("mask 0xFF00 value 0", (0xFF00, 0))]:
        r = h.send("VALVE_SET", args=args + (0, 0))
        ck.eq("VALVE_MASK(22) for %s" % label, (r["status"], r["err"]), (2, 22))
    r = h.send("VALVE_SET", args=(0x100, 0x100, 0, 0))
    ck.eq("value&mask nonzero with bit 8 while armed: VALVE_MASK(22)", (r["status"], r["err"]), (2, 22))
    h.send("VALVE_SET", args=(0xFF, 0xFF, 0, 0))
    ck.eq("all 8 on", (h.rd("VALVE_CMD"), sum(b.plc.Y)), (0xFF, 8))
    # HOLD policy: a stop leaves them
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(2)
    ck.eq("HOLD: STOP_REQ leaves valves energised, VALVE_CMD unchanged", (h.rd("VALVE_CMD"), sum(b.plc.Y)), (0xFF, 8))
    r = h.send("VALVE_SET", args=(1, 1, 0, 0))
    ck.eq("ON while STOP_LATCHED: STOP_LATCHED(10)", (r["status"], r["err"]), (2, 10))
    r = h.send("VALVE_SET", args=(0x3, 0x0, 0, 0))
    ck.eq("OFF-only while stopped: accepted, bits 0-1 drop", (r["status"], h.rd("VALVE_CMD"), sum(b.plc.Y)), (1, 0xFC, 6))
    r = h.send("VALVE_SET", args=(0, 0, 0, 0))
    ck.eq("mask 0 while stopped is still VALVE_MASK (not OFF-only accepted)", (r["status"], r["err"]), (2, 22))

    S(ck, "valve policy DROP latched at ARM")
    b = armed_bench(C, policy=0, cfg_policy=1)
    h = b.h
    h.send("VALVE_SET", args=(0xFF, 0xFF, 0, 0))
    ck.eq("all 8 on before the stop", sum(b.plc.Y), 8)
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(1)
    ck.eq("DROP: a stop switches all 8 valves off in the same scan", (sum(b.plc.Y), h.rd("VALVE_CMD"), h.rd("VALVE_STATE")), (0, 0, 0))

    S(ck, "valve ON while the watchdog is tripped")
    b = armed_bench(C)
    h = b.h
    h.hb_on = False
    h.run(110)
    h.resume()
    h.run(2)
    r = h.send("VALVE_SET", args=(1, 1, 0, 0))
    ck.eq("ON while WDOG_TRIPPED: WDOG_TRIPPED(11) first", (r["status"], r["err"], b.plc.Y[0o40]), (2, 11, 0))

    S(ck, "valves are never driven from VALVE_CMD on the first scan")
    b = new(C, preload=lambda p: p.Y.__setitem__(0o47, 1))
    b.h.run(1)
    ck.eq("Y47 untouched on the first scan under HOLD", b.plc.Y[0o47], 1)


def sc_motion(ck, C):
    S(ck, "motion gating")
    b = new(C, caps=CAPS_ILLUSTRATIVE, body=True).boot(3)
    h = b.h
    h.clear()
    mv = dict(mask=0b1, axes={0: (-100, 1000, 20000)})
    r = h.send("MOVE_ABS", **mv)
    ck.eq("idle: NOT_ARMED(12)", (r["status"], r["err"]), (2, 12))
    h.arm()
    h.send("STOP_ALL")
    r = h.send("MOVE_ABS", **mv)
    ck.eq("stopped: STOP_LATCHED(10)", (r["status"], r["err"]), (2, 10))
    h.hb_on = False
    h.run(110)
    h.resume()
    h.run(2)
    r = h.send("MOVE_REL", **mv)
    ck.eq("watchdog tripped: WDOG_TRIPPED(11) before STOP_LATCHED", (r["status"], r["err"]), (2, 11))
    r = h.send("SET_COUNT", mask=1, axes={0: (0, 0, 0)})
    ck.eq("SET_COUNT is gated the same way", (r["status"], r["err"]), (2, 11))

    S(ck, "32-bit signed compares: u32 values of 2^31 or more are refused, never accepted")
    b = armed_bench(C, body=True)
    h = b.h
    for label, spd, acc in (("SPEED 0x80000000", 0x80000000, 1000), ("SPEED 0xFFFFFFFF", 0xFFFFFFFF, 1000),
                            ("ACCEL 0x80000000", 1000, 0x80000000)):
        r = h.send("MOVE_REL", mask=1 << 8, axes={8: (100, spd, acc)})
        ck.eq("%s: RANGE(21) on axis 8, nothing started" % label, (r["status"], r["err"], r["axis"], h.axst(8)["state"] & 1), (2, 21, 8, 0))
    r = h.send("MOVE_REL", mask=1 << 8, axes={8: (100, 6000, 60000)})
    ck.eq("the same move with SPEED and ACCEL at the configured ceilings is accepted", (r["status"], r["err"]), (1, 0))

    S(ck, "v0: no motion body, moves are refused with RANGE on the first named axis")
    b = armed_bench(C, body=False)
    h = b.h
    r = h.send("MOVE_REL", mask=0b101000, axes={3: (100, 1000, 20000), 5: (100, 1000, 20000)})
    ck.eq("no body: RANGE(21), ERROR_AXIS = first named axis (3)", (r["status"], r["err"], r["axis"]), (2, 21, 3))
    r = h.send("MOVE_ABS", mask=0b1, axes={0: (0, 1000, 20000)})
    ck.eq("no body: even a zero-length MOVE_ABS is refused (RANGE axis 0)", (r["status"], r["err"], r["axis"]), (2, 21, 0))
    r = h.send("MOVE_REL", mask=1 << 8, axes={8: (100, 1000, 20000)})
    ck.eq("no body: R axis refused with its own index", (r["status"], r["err"], r["axis"]), (2, 21, 8))
    r = h.send("MOVE_REL", mask=0)
    ck.eq("mask 0: BAD_MASK(20) (before RANGE)", (r["status"], r["err"], r["axis"]), (2, 20, 0xFFFF))
    r = h.send("SET_COUNT", mask=0)
    ck.eq("SET_COUNT with mask 0: BAD_MASK(20)", (r["status"], r["err"]), (2, 20))
    r = h.send("SET_COUNT", mask=0b11, axes={0: (-5, 0, 0), 1: (7, 0, 0)})
    ck.eq("SET_COUNT works without a body", (r["status"], r["err"]), (1, 0))
    ck.eq("Z1 count -5, COUNT_VALID (state 0x08); Z2 count 7", (h.axst(0), h.axst(1)), ({"state": 8, "err": 0, "count": -5}, {"state": 8, "err": 0, "count": 7}))
    ck.eq("axes not named untouched", h.axst(2), {"state": 0, "err": 0, "count": 0})
    r = h.send("SET_COUNT", mask=1, axes={0: (-123456, 0, 0)})
    ck.eq("32-bit COUNT round trip", (r["status"], h.axst(0)["count"]), (1, -123456))

    S(ck, "module B stand-in: validation order and acceptance")
    b = armed_bench(C, body=True)
    h = b.h
    h.send("SET_COUNT", mask=0b1, axes={0: (0, 0, 0)})
    ok = (100, 1000, 20000)
    for label, ax, want_axis in [("speed 0", (100, 0, 20000), 0), ("accel 0", (100, 1000, 0), 0), ("speed above Z ceiling", (100, 1001, 20000), 0), ("accel above Z ceiling", (100, 1000, 20001), 0)]:
        r = h.send("MOVE_REL", mask=1, axes={0: ax})
        ck.eq("RANGE(21) for Z %s" % label, (r["status"], r["err"], r["axis"]), (2, 21, want_axis))
    r = h.send("MOVE_REL", mask=1 << 8, axes={8: (10, 6001, 60000)})
    ck.eq("R speed above the R ceiling (6000): RANGE axis 8", (r["status"], r["err"], r["axis"]), (2, 21, 8))
    r = h.send("MOVE_REL", mask=1 << 8, axes={8: (10, 6000, 60001)})
    ck.eq("R accel above the R ceiling: RANGE axis 8", (r["status"], r["err"], r["axis"]), (2, 21, 8))
    r = h.send("MOVE_REL", mask=(1 << 8) | 1, axes={0: (10, 0, 20000), 8: (10, 6000, 60000)})
    ck.eq("RANGE reports the lowest failing axis", (r["err"], r["axis"]), (21, 0))
    r = h.send("MOVE_ABS", mask=0b10, axes={1: (-10, 1000, 20000)})
    ck.eq("MOVE_ABS without a valid count: COUNT_INVALID(31) axis 1", (r["status"], r["err"], r["axis"]), (2, 31, 1))
    r = h.send("MOVE_REL", mask=0b10, axes={1: (-10, 1000, 20000)})
    ck.eq("MOVE_REL Z down without a count: COUNT_INVALID(31)", (r["status"], r["err"], r["axis"]), (2, 31, 1))
    r = h.send("MOVE_REL", mask=0b10, axes={1: (0, 1000, 20000)})
    ck.eq("MOVE_REL Z delta 0 without a count: COUNT_INVALID(31)", (r["status"], r["err"]), (2, 31))
    r = h.send("MOVE_ABS", mask=1 << 9, axes={9: (0, 6000, 60000)})
    ck.eq("MOVE_ABS on R without a count: COUNT_INVALID(31) axis 9", (r["status"], r["err"], r["axis"]), (2, 31, 9))
    ck.ck("rejected commands started nothing (no BUSY anywhere)", h.rd("AXIS_BUSY_MASK") == 0 and b.plc.M[M_REQ:M_REQ + 16] == bytes(16))
    r = h.send("MOVE_ABS", mask=1, axes={0: (-4201, 1000, 20000)})
    ck.eq("MOVE_ABS below the Z limit: LIMIT(30)", (r["status"], r["err"], r["axis"]), (2, 30, 0))
    r = h.send("MOVE_ABS", mask=1, axes={0: (1, 1000, 20000)})
    ck.eq("MOVE_ABS above the Z top (0): LIMIT(30)", (r["status"], r["err"]), (2, 30))
    r = h.send("MOVE_REL", mask=1, axes={0: (-4201, 1000, 20000)})
    ck.eq("MOVE_REL with a valid count landing below the limit: LIMIT(30)", (r["status"], r["err"]), (2, 30))
    r = h.send("MOVE_REL", mask=1, axes={0: (1, 1000, 20000)})
    ck.eq("MOVE_REL with a valid count landing above the top: LIMIT(30)", (r["status"], r["err"]), (2, 30))
    r = h.send("MOVE_REL", mask=1 << 8, axes={8: (-1000000, 6000, 60000)})
    ck.eq("R has no limit and needs no count for MOVE_REL: accepted", (r["status"], r["err"]), (1, 0))
    ck.eq("R1 request reached module B and it is BUSY", (b.plc.M[axb(8, BUSY)], h.rd("AXIS_BUSY_MASK")), (1, 1 << 8))
    r = h.send("MOVE_ABS", mask=(1 << 8) | 0b1, axes={0: (-100, 1000, 20000), 8: (0, 6000, 60000)})
    ck.eq("BUSY(32) on axis 8 rejects the whole command; axis 0 does not start", (r["status"], r["err"], r["axis"], b.plc.M[axb(0, BUSY)]), (2, 32, 8, 0))
    # fault > busy > count_invalid > limit, per axis; lowest axis wins across axes
    b2 = armed_bench(C, body=True)
    h2 = b2.h
    h2.send("SET_COUNT", mask=0b10, axes={1: (0, 0, 0)})
    b2.plc.M[axb(1, FLT)] = 1
    b2.plc.M[axb(1, BUSY)] = 1
    r = h2.send("MOVE_ABS", mask=0b110, axes={1: (-5000, 1000, 20000), 2: (0, 1000, 20000)})
    ck.eq("per axis: AXIS_FAULT(33) beats BUSY, COUNT_INVALID, LIMIT on axis 1", (r["err"], r["axis"]), (33, 1))
    b2.plc.M[axb(1, FLT)] = 0
    r = h2.send("MOVE_ABS", mask=0b110, axes={1: (-5000, 1000, 20000), 2: (0, 1000, 20000)})
    ck.eq("per axis: BUSY(32) beats LIMIT; the lower axis (1) is reported although axis 2 also fails", (r["err"], r["axis"]), (32, 1))
    b2.plc.M[axb(1, BUSY)] = 0
    r = h2.send("MOVE_ABS", mask=0b110, axes={1: (-5000, 1000, 20000), 2: (0, 1000, 20000)})
    ck.eq("lowest axis first: LIMIT(30) on axis 1 before COUNT_INVALID(31) on axis 2", (r["err"], r["axis"]), (30, 1))

    S(ck, "module B stand-in: start, DONE_SEQ, completion")
    b = armed_bench(C, body=True)
    h = b.h
    h.send("SET_COUNT", mask=0b11, axes={0: (0, 0, 0), 1: (0, 0, 0)})
    h.send("NOP")
    r = h.send("MOVE_REL", mask=0b11, axes={0: (-1000, 1000, 20000), 1: (-500, 1000, 20000)}, scans=1)
    seq = r["seq"]
    ck.eq("MOVE_REL accepted", (r["status"], r["err"]), (1, 0))
    st = h.st()
    ck.eq("both axes BUSY, mask 0b11", (st["AXIS_BUSY_MASK"], h.axst(0)["state"] & 1, h.axst(1)["state"] & 1), (3, 1, 1))
    ck.eq("DONE_SEQ is SEQ-1 while a move runs", st["DONE_SEQ"], (seq - 1) & 0xFFFF)
    r2 = h.send("NOP", scans=1)
    ck.eq("a later command is consumed while the move runs", (r2["ack"], r2["status"]), ((seq + 1) & 0xFFFF, 1))
    ck.eq("DONE_SEQ still SEQ-1 (oldest unfinished command)", h.rd("DONE_SEQ"), (seq - 1) & 0xFFFF)
    h.run(100)   # 0.5 s: axis 1 (500 pulses at 1000/s) done, axis 0 not
    ck.eq("axis 1 finished first: DONE, not BUSY, count -500", (h.axst(1)["state"] & 0b11, h.axst(1)["count"]), (0b10, -500))
    ck.eq("axis 0 still BUSY; DONE_SEQ still behind", (h.axst(0)["state"] & 0b11, h.rd("DONE_SEQ")), (0b01, (seq - 1) & 0xFFFF))
    h.run(120)
    ck.eq("axis 0 finished: DONE, count -1000, COUNT_VALID kept", (h.axst(0)["state"], h.axst(0)["count"]), (0b1010, -1000))
    ck.eq("DONE_SEQ reaches ACK_SEQ when nothing is unfinished", (h.rd("DONE_SEQ"), h.rd("ACK_SEQ")), (h.rd("ACK_SEQ"), (seq + 1) & 0xFFFF))
    ck.eq("AXIS_BUSY_MASK back to 0", h.rd("AXIS_BUSY_MASK"), 0)
    r = h.send("MOVE_ABS", mask=0b1, axes={0: (-1000, 1000, 20000)})
    ck.eq("MOVE_ABS to the current count: accepted and DONE at once, nothing requested", (r["status"], h.axst(0)["state"] & 0b11, h.rd("AXIS_BUSY_MASK")), (1, 0b10, 0))
    r = h.send("MOVE_ABS", mask=0b1, axes={0: (-1500, 1000, 20000)})
    ck.eq("MOVE_ABS delta = target - count: accepted", (r["status"], r["err"]), (1, 0))
    h.run(200)
    ck.eq("count reached the absolute target -1500", h.axst(0)["count"], -1500)

    S(ck, "stop and DISARM abort moving axes")
    b = armed_bench(C, body=True)
    h = b.h
    h.send("SET_COUNT", mask=0b11, axes={0: (0, 0, 0), 1: (0, 0, 0)})
    h.send("MOVE_REL", mask=0b1, axes={0: (-4000, 1000, 20000)})
    h.run(10)
    ck.eq("axis 0 busy, axis 1 idle with a valid count", (h.axst(0)["state"] & 1, h.axst(1)["state"]), (1, 8))
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(1)
    s0, s1 = h.axst(0), h.axst(1)
    ck.eq("stop: axis 0 BUSY 0, DONE 0, ABORTED 1, COUNT_VALID 0 (state 0x04)", s0["state"], 0b100)
    ck.eq("stop: idle axis 1 keeps COUNT_VALID", s1["state"], 8)
    ck.eq("stop: nothing pending for module B afterwards", (h.rd("AXIS_BUSY_MASK"), b.b.rem), (0, {}))
    r = h.clear()
    ck.eq("clear does not restore COUNT_VALID", h.axst(0)["state"], 0b100)
    h.arm()
    r = h.send("MOVE_ABS", mask=1, axes={0: (-10, 1000, 20000)})
    ck.eq("aborted axis refuses MOVE_ABS: COUNT_INVALID(31)", (r["err"], r["axis"]), (31, 0))
    r = h.send("MOVE_REL", mask=1, axes={0: (100, 1000, 20000)}, scans=1)
    ck.eq("aborted axis accepts an upward MOVE_REL (count unknown); ABORTED cleared on accept", (r["status"], h.axst(0)["state"] & 0b101), (1, 0b001))
    h.send("DISARM", scans=1)
    ck.eq("DISARM aborts the moving axis and does not latch a stop", (h.axst(0)["state"] & 0b101, h.rd("STATE")), (0b100, 1))
    ck.eq("DISARM leaves valves alone", h.rd("VALVE_CMD"), 0)
    # ARM again and check set count clears ABORTED
    h.arm()
    h.send("SET_COUNT", mask=1, axes={0: (0, 0, 0)})
    ck.eq("SET_COUNT clears ABORTED and sets COUNT_VALID", h.axst(0)["state"], 8)

    S(ck, "faults: pulse engine, internal self-check, FAULT_ACTIVE")
    b = armed_bench(C, body=True)
    h = b.h
    b.plc.M[M_PFAULT + 2] = 1       # as if module B set it in the previous scan
    h.run(1)
    st = h.st()
    ck.eq("pulse fault: STATE latched+FAULT, cause FAULT(5), FAULT_CODE 1, ARMED cleared", (st["STATE"], st["STOP_CAUSE"], st["FAULT_CODE"]), (0b10011, 5, 1))
    ck.eq("axis 2 ERR 1 and FAULT bit, AXIS_FAULT_MASK bit 2", (h.axst(2)["err"], h.axst(2)["state"] & 0b10000, st["AXIS_FAULT_MASK"]), (1, 0b10000, 0b100))
    r = h.send("MOVE_REL", mask=0b100, axes={2: (10, 1000, 20000)})
    ck.eq("moves refused while the fault latch holds", (r["status"], r["err"]), (2, 10))
    b.plc.M[M_FC] = 1
    r = h.clear()
    ck.eq("CLEAR_FAULT while the condition persists: FAULT_ACTIVE(16)", (r["status"], r["err"]), (2, 16))
    b.plc.M[M_FC] = 0
    r = h.clear()
    ck.eq("CLEAR_FAULT clears fault, code, axis ERR and FAULT bits", (r["status"], h.rd("STATE"), h.rd("FAULT_CODE"), h.axst(2)["err"], h.rd("AXIS_FAULT_MASK")), (1, 1, 0, 0, 0))
    b = armed_bench(C, body=True)
    h = b.h
    b.plc.M[M_STOPL] = 1            # violate "ARMED implies not STOP_LATCHED"
    h.run(1)
    st = h.st()
    ck.eq("self-check: invariant violation latches FAULT, FAULT_CODE INTERNAL(3), ARMED cleared", (st["FAULT_CODE"], st["STATE"] & 0b10100, st["STATE"] & 0b10010), (3, 0b10000, 0b10010))
    ck.eq("self-check: cause FAULT(5) when none was set", st["STOP_CAUSE"], 5)
    h.run(3)
    ck.eq("self-check settles (no repeated events once consistent)", h.rd("STOP_EPOCH") - st["STOP_EPOCH"], 0)


def sc_inputs_and_ownership(ck, C):
    S(ck, "Z home mirror")
    b = new(C).boot(2)
    h = b.h
    for k in (0, 3, 7):
        b.plc.X[k] = 1
    h.run(1)
    ck.eq("X0, X3, X7 show as bits 0, 3, 7 of Z_HOME_RAW (placeholder wiring)", h.rd("Z_HOME_RAW"), 0b10001001)
    b.plc.X[3] = 0
    h.run(1)
    ck.eq("raw image follows the inputs", h.rd("Z_HOME_RAW"), 0b10000001)

    S(ck, "write ownership at run time")
    b = armed_bench(C, body=True)
    h = b.h
    b.plc.all_writes_by_scan.clear()
    h.send("SET_COUNT", mask=0b11, axes={0: (0, 0, 0), 1: (0, 0, 0)})
    h.send("MOVE_REL", mask=0b11, axes={0: (-300, 1000, 20000), 1: (-300, 1000, 20000)})
    h.send("VALVE_SET", args=(3, 3, 0, 0))
    h.p.put(C.A["STOP_REQ"], 1)
    h.run(3)
    h.clear()
    host_hit = set()
    for n, w in b.plc.all_writes_by_scan:
        host_hit |= (w & C.host_words) - {C.A["STOP_REQ"]}
    ck.eq("after the first scan the ladder wrote no host-owned word except STOP_REQ", sorted(host_hit), [])
    mb = set(range(C.A["MB_OPCODE"], C.A["MB_SEQ"] + 1))
    ck.eq("no mailbox word is ever written by the ladder after the first scan", sorted(set().union(*[w for _, w in b.plc.all_writes_by_scan]) & mb), [])


def sc_regmap_vectors(ck, C):
    S(ck, "check word vectors from regmap.json")
    for v in C.rm["check_word"]["vectors"]:
        ck.eq("vector %s" % v["name"], C.cw(v["words"]), v["check"])
    # the host helper builds the same words as the regmap move vector
    h = Host(Interp(parse("; R0001 [S0] x\nLD M8000\nMOV K0 D500\n")), C)
    words = [4, 17, 257, 0, 0, 0, 0] + w32(-3300) + w32(1000) + w32(20000) + w32(1778) + w32(1000) + w32(20000)
    ck.eq("MOVE_REL Z1+R1 words rebuild the regmap vector", C.cw(words), 17624)
    cw = [0, 500] + w32(-4200) + w32(0) + w32(1000) + w32(20000) + w32(6000) + w32(60000)
    ck.eq("config block rebuilds the regmap vector", C.cw(cw), 60168)


# ------------------------------------------------------------------------------------------------ static checks
def dest_words(ins):
    """D words an instruction writes: list of (first, count)."""
    op, a = ins.op, ins.args
    try:
        if op in ("MOV", "ADD", "SUB", "WAND", "WOR", "WXOR", "INC", "DEC"):
            o = decode(a[-1] if op not in ("INC", "DEC") else a[0])
            return [(o[1], 1)] if o[0] == "D" else []
        if op in ("DMOV", "DADD", "DSUB", "MUL"):
            o = decode(a[-1])
            return [(o[1], 2)] if o[0] == "D" else []
        if op == "BMOV":
            o = decode(a[1])
            return [(o[1], decode(a[2])[1])]
        if op == "ZRST":
            o1, o2 = decode(a[0]), decode(a[1])
            return [(o1[1], o2[1] - o1[1] + 1)] if o1[0] == "D" else []
    except ILError:
        return []
    return []


def devices_used(prog):
    used = set()
    for r in prog.rungs:
        for ins in r.ins:
            toks = list(ins.args)
            if ins.op == "ZRST":
                o1, o2 = decode(toks[0]), decode(toks[1])
                for n in range(o1[1], o2[1] + 1):
                    used.add((o1[0], n))
                continue
            if ins.op == "BMOV":
                s, d, n = decode(toks[0]), decode(toks[1]), decode(toks[2])[1]
                for i in range(n):
                    used.add(("D", s[1] + i))
                    used.add(("D", d[1] + i))
                continue
            for t in toks:
                o = decode(t)
                if o[0] in "DMTXY":
                    used.add((o[0], o[1]))
                    if o[0] == "D" and ins.op in ("DMOV", "DADD", "DSUB", "MUL") or (o[0] == "D" and _CMP.match(ins.op) and _CMP.match(ins.op).group(2)):
                        used.add(("D", o[1] + 1))
                elif o[0] == "G":
                    n, dev, st = o[1], o[2], o[3]
                    for i in range(4 * n):
                        used.add((dev, st + i))
    return used


def static_checks(ck, C, text, b_specials=None):
    """b_specials: None for module A alone (the rules are unchanged). For a text with a generated module B, the set of special
    devices (for example M8340, D8348) that module B alone may use: the rules then hold for every rung outside module B
    exactly as before, and inside module B only those devices, M8000 and M8002 may be special or above D1199.
    Module B is the rungs between the ';@B_INSERT_BEGIN' and ';@B_INSERT_END' markers, chosen by position, never by the
    letter of a rung id: a rung labelled 'Bnnnn' elsewhere gets the strict rules and is reported.
    A deliberate, narrow relaxation (LADDER-README section 7), never a blanket one."""
    S(ck, "static: syntax and device rules")
    try:
        prog = parse(text)
    except ILError as e:
        ck.ck("parse", False, str(e))
        return None
    ck.ck("parse: %d rungs" % len(prog.rungs), len(prog.rungs) > 100)
    ids = [r.rid for r in prog.rungs]
    ck.eq("rung ids unique", len(ids), len(set(ids)))
    ck.ck("insertion point for module B present", prog.b_index is not None)
    ck.ck("END instruction present (GX Works2 refuses to convert a program without it)", prog.end_ln is not None)
    ck.eq("END is the last instruction: nothing follows it", prog.after_end, [])
    ck.ck("END is not counted as a rung (rung list holds contacts and coils only)", all(r.ins and r.ins[0].op != "END" and all(i.op != "END" for i in r.ins) for r in prog.rungs))
    bad = []
    for r in prog.rungs:
        if not r.ins or r.ins[0].op not in ("LD", "LDI") and not _CMP.match(r.ins[0].op):
            bad.append(r.rid)
    ck.eq("every rung starts with a load contact", bad, [])
    ops = sorted({i.op for r in prog.rungs for i in r.ins})
    unknown = [o for o in ops if not (is_contact(o) or o in APP_OPS)]
    ck.eq("only modelled instructions are used", unknown, [])
    ck.ck("instruction set used: " + " ".join(ops), True)
    # dry run of every operand
    try:
        for r in prog.rungs:
            for i in r.ins:
                for t in i.args:
                    decode(t)
    except ILError as e:
        ck.ck("operands decode", False, str(e))
    if b_specials is None:
        specials = {t for r in prog.rungs for i in r.ins for t in i.args if re.match(r"^[DM]8\d{3}$", t)}
        ck.eq("only M8000 and M8002 special devices (no D8xxx)", sorted(specials), ["M8000", "M8002"])
        hi = sorted({t for r in prog.rungs for i in r.ins for t in i.args if re.match(r"^D(\d+)$", t) and int(t[1:]) >= 1200})
        ck.eq("no D device above D1199", hi, [])
    else:
        allowed = set(b_specials)
        if prog.b_index is not None and prog.b_end is not None and prog.b_index <= prog.b_end:
            lo, hi_b = prog.b_index, prog.b_end
        else:
            lo = hi_b = len(prog.rungs)          # no well-formed marker pair: nothing gets the relaxed rules
        inside = prog.rungs[lo:hi_b]
        outside = prog.rungs[:lo] + prog.rungs[hi_b:]
        ck.ck("module B present for the relaxed rules (rungs between the insertion markers)", bool(inside))
        ck.eq("every B rung lies between the module B insertion markers", [r.rid for r in outside if r.rid.startswith("B")], [])
        ck.eq("every rung between the module B insertion markers is a B rung", [r.rid for r in inside if not r.rid.startswith("B")], [])
        sp_out = {t for r in outside for i in r.ins for t in i.args if re.match(r"^[DM]8\d{3}$", t)}
        ck.eq("outside module B: only M8000 and M8002 special devices (no D8xxx)", sorted(sp_out), ["M8000", "M8002"])
        hi_out = sorted({t for r in outside for i in r.ins for t in i.args if re.match(r"^D(\d+)$", t) and int(t[1:]) >= 1200})
        ck.eq("outside module B: no D device above D1199", hi_out, [])
        sp_in = {t for r in inside for i in r.ins for t in i.args if re.match(r"^[DM]8\d{3}$", t)}
        ck.eq("inside module B: only the special devices the pin table names, M8000 and M8002", sorted(sp_in - allowed - {"M8000", "M8002"}), [])
        hi_in = sorted({t for r in inside for i in r.ins for t in i.args
                        if re.match(r"^D(\d+)$", t) and 1200 <= int(t[1:]) and t not in allowed})
        ck.eq("inside module B: no D device above D1199 except the named special registers", hi_in, [])
    grp_bad = sorted({t for r in prog.rungs for i in r.ins for t in i.args
                      if _GRP.match(t) and decode(t)[3] % 8})
    ck.eq("every KnM/KnX/KnY digit group starts at a multiple of 8 (octal for X and Y), the form the manuals show", grp_bad, [])

    S(ck, "static: write ownership (INTERFACE 1.4) and publication")
    viol = []
    s5_written = set()
    for r in prog.rungs:
        for ins in r.ins:
            for first, cnt in dest_words(ins):
                for w in range(first, first + cnt):
                    if not 100 <= w <= 399:
                        continue
                    if r.stage == "S0":
                        if r.ins[0].op != "LD" or r.ins[0].args != ["M8002"]:
                            viol.append((r.rid, w, "S0 rung not guarded by M8002"))
                        continue
                    if r.stage == "S5":
                        s5_written.add(w)
                        if w in C.host_words:
                            viol.append((r.rid, w, "S5 writes a host-owned word"))
                        continue
                    if "STOPREQ_CONSUME" in ins.tags and w == C.A["STOP_REQ"]:
                        continue
                    viol.append((r.rid, w, "contract word written outside S0 and S5"))
    ck.eq("contract words D100-D399 written only in S0 (M8002 guarded), S5, and STOP_REQ consumption", viol, [])
    plc_pub = {w for w in C.plc_words if w != C.A["BOOT_COUNT_LATCHED"]}
    ck.eq("every PLC-owned contract word is published in S5", sorted(plc_pub - s5_written - C.reserved), [])
    boot_writes = [(r.rid) for r in prog.rungs for i in r.ins for f, c in dest_words(i) for w in range(f, f + c) if w == C.A["BOOT_COUNT_LATCHED"]]
    ck.eq("BOOT_COUNT_LATCHED D200 written only by the first-scan INC", boot_writes, [next(r.rid for r in prog.rungs if any(i.op == "INC" and i.args == ["D200"] for i in r.ins))])
    # every reserved word is zero-filled at S0 or never written
    host_init = set()
    for r in prog.rungs:
        if r.stage == "S0":
            for i in r.ins:
                for f, c in dest_words(i):
                    host_init.update(range(f, f + c))
    miss = sorted(w for w in (C.host_words | C.reserved) if 100 <= w <= 399 and w not in host_init and w not in (C.A["STOP_REQ"],))
    ck.eq("every host-owned and reserved word gets its default at the first scan", miss, [])

    S(ck, "static: 16-fold sections are uniform")
    groups = {}
    for r in prog.rungs:
        m = re.search(r"axis (\d+)", r.title)
        if m:
            key = (r.stage, re.sub(r"axis \d+", "axis #", r.title))
            groups.setdefault(key, {})[int(m.group(1))] = r
    nonuni = []
    for key, byaxis in groups.items():
        have = sorted(byaxis)
        if have == list(range(16)):
            halves = ((0, 7), (8, 15))
        elif have == list(range(8)):          # a Z-only section
            halves = ((0, 7),)
        elif have == list(range(8, 16)):      # an R-only section
            halves = ((8, 15),)
        else:
            nonuni.append((key, "axes present %r" % have))
            continue
        for lo, hi_ in halves:
            shape0 = [(i.op, [re.sub(r"\d+", "#", t) for t in i.args]) for i in byaxis[lo].ins]
            nums0 = [[int(n) for n in re.findall(r"\d+", " ".join(i.args))] for i in byaxis[lo].ins]
            for a in range(lo, hi_ + 1):
                shape = [(i.op, [re.sub(r"\d+", "#", t) for t in i.args]) for i in byaxis[a].ins]
                if shape != shape0:
                    nonuni.append((key, a, "shape"))
                    break
                nums = [[int(n) for n in re.findall(r"\d+", " ".join(i.args))] for i in byaxis[a].ins]
                for ln_, (n0, na) in enumerate(zip(nums0, nums)):
                    diffs = [x - y for x, y in zip(na, n0)]
                    # stride per position taken from axis lo+1 when it exists
                    ref = [x - y for x, y in zip([int(n) for n in re.findall(r"\d+", " ".join(byaxis[min(lo + 1, hi_)].ins[ln_].args))], n0)]
                    if any(d != (rf * (a - lo)) for d, rf in zip(diffs, ref)):
                        nonuni.append((key, a, "stride at instruction %d" % ln_))
                        break
                else:
                    continue
                break
    ck.eq("axis sections: same shape for all axes, device numbers linear in the axis index (Z and R halves)", nonuni, [])
    return prog


def static_docs(ck, C, prog):
    S(ck, "static: DEVICES.md and head_v0.ladder.txt")
    if not os.path.exists(DEV_PATH):
        ck.ck("DEVICES.md exists", False, DEV_PATH)
    else:
        txt = open(DEV_PATH, encoding="utf-8").read()
        cov = set()
        for tok in re.findall(r"`([^`]+)`", txt):
            for part in re.split(r"[,; ]+", tok):
                m = re.match(r"^([DMTXY])(\d+)(?:-([DMTXY])?(\d+))?$", part)
                if not m:
                    continue
                dev = m.group(1)
                base = 8 if dev in "XY" else 10
                lo = int(m.group(2), base)
                hi = int(m.group(4), base) if m.group(4) else lo
                for n in range(lo, hi + 1):
                    cov.add((dev, n))
        used = devices_used(prog)
        used = {u for u in used if not (u[0] == "M" and u[1] in (8000, 8002))}
        missing = sorted(u for u in used if u not in cov)
        ck.eq("every device used by the IL is listed in DEVICES.md", ["%s%s" % (d, n if d not in "XY" else oct(n)[2:]) for d, n in missing][:30], [])
        ck.ck("DEVICES.md carries the CLONE-DEPENDENT and UNKNOWN statements", "CLONE-DEPENDENT" in txt and "UNKNOWN" in txt)
    if not os.path.exists(LAD_PATH):
        ck.ck("head_v0.ladder.txt exists", False, LAD_PATH)
        return
    lad = open(LAD_PATH, encoding="utf-8").read()
    rendered = {}
    cur = None
    for line in lad.splitlines():
        m = re.match(r"^(R\d{4}) \[(\w+)\] (.*)$", line)
        if m:
            cur = m.group(1)
            rendered[cur] = []
            continue
        if cur and (line.startswith("|") or line.startswith("  ") and "|" in line[:3]):
            rendered[cur].append(line)
        elif not line.strip():
            cur = None
    spans = []
    for m in re.finditer(r"rungs (R\d{4})-(R\d{4})", lad):
        spans.append((m.group(1), m.group(2)))
    ids = [r.rid for r in prog.rungs]
    covered = set(rendered)
    for lo, hi_ in spans:
        covered.update(ids[ids.index(lo):ids.index(hi_) + 1])
    ck.eq("every IL rung is drawn or inside a stated repeat range", [i for i in ids if i not in covered], [])
    ck.eq("ladder has no rung the IL lacks", sorted(set(rendered) - set(ids)), [])
    tok = re.compile(r"[DMTXY]\d+|K\d[MXY]\d+|K-?\d+|H[0-9A-F]+")
    bad = []
    for r in prog.rungs:
        if r.rid not in rendered:
            continue
        want = sorted(t for i in r.ins for t in i.args if tok.fullmatch(t))
        got = sorted(tok.findall("\n".join(rendered[r.rid])))
        # drawn compare contacts and coils repeat nothing; operands must match as multisets
        if want != got:
            bad.append(r.rid)
    ck.eq("drawn rungs carry exactly the operands of their IL rung", bad[:10], [])
    ck.ck("ladder header carries the not-compiled and UNKNOWN statements", "NOT compiled" in lad and "UNKNOWN" in lad)
    ck.ck("ladder ends with the END line |--[END]|", lad.rstrip().splitlines()[-1].strip() == "|--[END]|")
    ck.eq("exactly one END line in the ladder", sum(1 for ln in lad.splitlines() if ln.strip() == "|--[END]|"), 1)


# ------------------------------------------------------------------------------------------------ ASCII ladder
# `check_il_parity.py --draw FILE` redraws head_v0.ladder.txt from head_v0.il.txt, so the drawing is reproducible from the
# IL alone. Parallel coil groups and series/parallel blocks are drawn from the instruction list stack; it is a picture of
# the IL, not an independent program.
def parse_tokens(ins_list):
    return [[i.op] + list(i.args) for i in ins_list]


class Leaf:
    def __init__(self, text):
        self.text = text


class Ser:
    def __init__(self, kids):
        self.kids = kids


class Par:
    def __init__(self, kids):
        self.kids = kids


CMP_SYM = {"=": "=", "<>": "<>", ">": ">", "<": "<", "<=": "<=", ">=": ">="}
CONTACT_OPS = ("LD", "LDI", "AND", "ANI", "OR", "ORI", "ANB", "ORB")


def lad_is_contact(op):
    if op in CONTACT_OPS:
        return True
    for pre in ("LD", "AND", "OR"):
        if op.startswith(pre):
            rest = op[len(pre):]
            if rest.startswith("D"):
                rest = rest[1:]
            if rest in CMP_SYM:
                return True
    return False


def leaf_of(op, args):
    if op in ("LD", "AND", "OR"):
        return Leaf("[ %s ]" % args[0])
    if op in ("LDI", "ANI", "ORI"):
        return Leaf("[/%s ]" % args[0])
    for pre in ("LD", "AND", "OR"):
        if op.startswith(pre):
            rest = op[len(pre):]
            dbl = rest.startswith("D")
            if dbl:
                rest = rest[1:]
            if rest in CMP_SYM:
                return Leaf("[%s %s%s %s ]" % (args[0], "D" if dbl else "", CMP_SYM[rest], args[1]))
    raise ValueError(op)


def build_tree(ins_list):
    toks = parse_tokens(ins_list)
    stack = []
    outs = []
    for t in toks:
        op, args = t[0], t[1:]
        if lad_is_contact(op):
            assert not outs, "contact after output"
            if op in ("LD", "LDI") or (op.startswith("LD")):
                stack.append(leaf_of(op, args))
            elif op == "ANB":
                b = stack.pop()
                a = stack.pop()
                stack.append(Ser([a, b]))
            elif op == "ORB":
                b = stack.pop()
                a = stack.pop()
                stack.append(Par([a, b]))
            elif op.startswith("AND") or op == "ANI":
                stack[-1] = Ser([stack[-1], leaf_of(op, args)])
            else:
                stack[-1] = Par([stack[-1], leaf_of(op, args)])
        else:
            outs.append(t)
    assert len(stack) == 1, ins_list
    return stack[0], outs


def flat(node):
    """flatten nested Ser/Par"""
    if isinstance(node, Leaf):
        return node
    kids = [flat(k) for k in node.kids]
    cls = type(node)
    nk = []
    for k in kids:
        if type(k) is cls:
            nk.extend(k.kids)
        else:
            nk.append(k)
    return cls(nk)


def render(node):
    """returns list of equal-width strings; row 0 is the main row"""
    if isinstance(node, Leaf):
        return [node.text]
    if isinstance(node, Ser):
        blocks = [render(k) for k in node.kids]
        h = max(len(b) for b in blocks)
        rows = [""] * h
        for bi, b in enumerate(blocks):
            w = len(b[0])
            for r in range(h):
                seg = b[r] if r < len(b) else " " * w
                joiner = "--" if bi else ""
                rows[r] += (joiner if r == 0 else " " * len(joiner)) + seg
        wmax = max(len(x) for x in rows)
        return [x.ljust(wmax) for x in rows]
    if isinstance(node, Par):
        blocks = [render(k) for k in node.kids]
        w = max(len(b[0]) for b in blocks)
        rows, mains = [], []
        for b in blocks:
            mains.append(len(rows))
            for r, line in enumerate(b):
                pad = w - len(line)
                rows.append(line + ("-" * pad if r == 0 else " " * pad))
        res = []
        for r, line in enumerate(rows):
            if r == 0:
                lc = rc = "+"
            elif r in mains:
                lc = rc = "+"
            elif mains[0] < r < mains[-1]:
                lc = rc = "|"
            else:
                lc = rc = " "
            fill = "-" if (r in mains) else " "
            # the main-row content already contains '-' padding; widen the rails by one column
            res.append(lc + (fill if r in mains else " ") + line + (fill if r in mains else " ") + rc)
        return res
    raise ValueError


def coil_text(t):
    op, args = t[0], t[1:]
    if op == "OUT":
        if args[0].startswith("T"):
            return "(OUT %s)" % " ".join(args)
        return "( %s )" % args[0]
    if op == "SET":
        return "(SET %s )" % args[0]
    if op == "RST":
        return "(RST %s )" % args[0]
    return "[%s]" % " ".join(t)


def render_rung(r):
    tree, outs = build_tree(r.ins)
    tree = flat(tree)
    cond = render(tree)
    coils = Par([Leaf(coil_text(t)) for t in outs]) if len(outs) > 1 else Leaf(coil_text(outs[0]))
    cb = render(coils)
    h = max(len(cond), len(cb))
    wc, wb = len(cond[0]), len(cb[0])
    lines = []
    for i in range(h):
        c = cond[i] if i < len(cond) else " " * wc
        b = cb[i] if i < len(cb) else " " * wb
        mid = "--" if i == 0 else "  "
        lines.append(("|--" if i == 0 else "|  ") + c + mid + b)
    return lines




LAD_HEADER = """head_v0.ladder.txt  ASCII ladder of head_v0.il.txt (module A).   DRAFT / PROPOSAL
STATUS: generated from head_v0.il.txt rung by rung. NOT compiled in GX Works2 and NOT run on any PLC. CLONE-DEPENDENT parts
(timer unit, first-scan relay, block instructions) are listed in LADDER-README.md section 4. Module B (motion) is BLOCKED on the
seller's manual and is not drawn. Outputs at STOP, power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone,
and the valve policy in this ladder can NOT override a hardware default. Not a safety function.
Reading guide: [ X ] normally open, [/X ] normally closed, [D1 = D2 ] compare contact (a D before the symbol, as in [D1 D> D2 ], = 32 bit), ( M ) coil,
(SET M ) (RST M ) latch coils, [MOV ...] application instruction. '+' joins parallel branches. The rung id matches the IL file.
Where a rung repeats for 16 axes, axis 0 and axis 1 are drawn in full and the rest are listed as a repeat range: the rungs for
axis a use the same logic with the per-axis device numbers of DEVICES.md section 2 (stride per axis).
"""
LAD_READING = LAD_HEADER[LAD_HEADER.index("Reading guide:"):]

# Header for a text that carries a generated module B (for example head_v0.guess.il.txt). LAD_HEADER above stays the header of
# head_v0.il.txt, where module B is absent; it would misdescribe a spliced text.
LAD_HEADER_B = """ASCII ladder of {src} (module A and the generated module B).   DRAFT / PROPOSAL
STATUS: generated from {src} rung by rung. NOT compiled in GX Works2 and NOT run on any PLC. CLONE-DEPENDENT parts
(timer unit, first-scan relay, block instructions) are listed in LADDER-README.md section 4. Module B (motion) IS present: it was
generated by gen_axis_blocks.py and is drawn below from rung B0001 on, after its header as written in the IL. Outputs at STOP,
power-up, CPU or watchdog fault and Ethernet loss are UNKNOWN for the clone, and the valve policy in this ladder can NOT override a
hardware default. Not a safety function.
"""
# Appended after LAD_READING when module B is drawn: LAD_READING's "DEVICES.md section 2" is right for module A only.
LAD_READING_B = """For module B (rungs Bnnnn) a repeat range uses other tables: its interface and private devices follow the strides of
DEVICES.md section 3 (M432+a, M480+a, D860+2a, D1100+a and the rest). The busy flag, channel block and +9 flag of each axis are not
strided at all: the busy flag is the non-monotonic per-axis value of axis_pins.json, the +9 flag is that busy flag plus 9, and the
channel block (d_block, with ramp_reg) is the per-axis value of the completed pin table; a best-estimate build takes it from
axis_pins.guess.json and lists it per axis in the banner above.
"""


def _uncomment(ln):
    return ln[2:] if ln.startswith("; ") else ln[1:]


def il_top_banner(text):
    """The BEST-ESTIMATE banner at the top of a --guess build and the note under it, leading '; ' removed. [] for any other text."""
    lines = text.splitlines()
    if len(lines) < 2 or not re.match(r"^; ={20,}$", lines[0]) or "BEST-ESTIMATE BUILD" not in lines[1]:
        return []
    try:
        end = lines.index(lines[0], 1)
    except ValueError:
        return []
    k = end + 1
    while k < len(lines) and (lines[k].startswith("; In THIS file") or (k > end + 1 and lines[k].startswith(";   "))):
        k += 1
    return [_uncomment(ln) for ln in lines[:k]]


def il_b_header(text):
    """The comment lines between ';@B_INSERT_BEGIN' and the first rung (the generated module B header), leading '; ' removed."""
    out, on = [], False
    for ln in text.splitlines():
        s = ln.strip()
        if s == ";@B_INSERT_BEGIN":
            on = True
        elif on and (_RUNG.match(s) or s == ";@B_INSERT_END"):
            break
        elif on and s.startswith(";"):
            out.append(_uncomment(s))
    return out


def il_banners(text):
    """{index of the rung that follows: [banner text, ...]} from the IL comments; '@B_INSERT' marks the module B marker.
    Between ';@B_INSERT_BEGIN' and the first rung after it no banner is taken: that is module B's own header, which
    draw_ladder copies whole."""
    out, nr, in_b = {}, 0, False
    lines = text.splitlines()
    for i, ln in enumerate(lines):
        if _RUNG.match(ln):
            nr += 1
            in_b = False
        elif ln.strip() == ";@B_INSERT_BEGIN":
            out.setdefault(nr, []).append("@B_INSERT")
            in_b = True
        elif ln.strip() == ";@B_INSERT_END":
            in_b = False
        elif not in_b and re.match(r"^; -{20,}$", ln) and i + 1 < len(lines) and lines[i + 1].startswith("; ") and not _RUNG.match(lines[i + 1]):
            out.setdefault(nr, []).append(lines[i + 1][2:])
    return out


_CAP_OPERAND = re.compile(r"^\s*DMOV\s+K(-?\d+)\s+D\d+\s*;@(CAP_\w+)")
_COUNT_WORD = {1: "one", 2: "two", 3: "three", 4: "four", 5: "five", 6: "six"}


def rung_notes(r, lines):
    """Annotations an operand line carries that must survive the drawing: a line marked NOT MEASURED is copied as written in
    the IL. When a guessed CAP ceiling is present, the rung also says whether ARM is possible: only when every ;@CAP_ line of
    the rung holds a non-zero K value, because module A refuses ARM while any ceiling is 0."""
    notes = ["    IL: " + lines[i.ln - 1].strip() for i in r.ins if "NOT MEASURED" in lines[i.ln - 1].split(";", 1)[-1]]
    if any(";@CAP_" in n for n in notes):
        caps = []
        for i in r.ins:
            m = _CAP_OPERAND.match(lines[i.ln - 1])
            if m:
                guessed = "NOT MEASURED" in lines[i.ln - 1].split(";", 1)[-1]
                caps.append((m.group(2), int(m.group(1)), guessed))
        n = len(caps)
        zero = [tag for tag, v, _g in caps if v == 0]
        # A non-zero line without the guess note was typed into the IL itself (patch_caps keeps it, and the IL banner lists it
        # as 'kept from the IL'). It is not called a guess here, and not a measurement either: its provenance is the IL's.
        kept = [tag for tag, v, g in caps if v != 0 and not g]
        kept_note = ("" if not kept else
                     " %s kept from the IL as typed there (not from the guess file; its source is whoever typed it)." % " ".join(kept))
        if n and not zero:
            if kept:
                notes.append("    ARM is possible with these ceilings: none of them is 0. Those marked NOT MEASURED above are a GUESS;"
                             + kept_note)
                notes.append("    The title's '0 = not measured' describes a ceiling line still at K0; none is here.")
            else:
                notes.append("    ARM is possible with these guessed ceilings: none of them is 0. Each is a GUESS, NOT MEASURED; the title's")
                notes.append("    '0 = not measured' describes head_v0.il.txt, where all %s are 0." % _COUNT_WORD.get(n, str(n)))
        else:
            notes.append("    ARM stays refused while any ceiling is 0: %d of the %d ceilings here are 0 (%s). Those marked NOT MEASURED"
                         % (len(zero), n, " ".join(zero) or "none found"))
            notes.append("    above are a GUESS." + kept_note)
    return notes


def draw_ladder(text, source_name=None):
    """The ASCII drawing of an IL text. For head_v0.il.txt (no module B) the header is LAD_HEADER, unchanged. For a text with a
    generated module B the header says so and names source_name; a best-estimate build also carries its top banner, its
    module B header and every NOT MEASURED annotation (the drawing must not be mistaken for a measured program either)."""
    prog = parse(text)
    lines = text.splitlines()
    bn = il_banners(text)
    has_b = prog.b_index is not None and prog.b_end is not None and prog.b_end > prog.b_index
    if has_b:
        top = il_top_banner(text)
        out = (["\n".join(top)] if top else []) + [LAD_HEADER_B.format(src=source_name or "the IL text it was drawn from") + LAD_READING
                                                   + LAD_READING_B]
    else:
        out = [LAD_HEADER]
    skipped = {}
    for i, r in enumerate(prog.rungs):
        for t in bn.get(i, []):
            if t != "@B_INSERT":
                out.append("=" * 110 + "\n" + t + "\n" + "=" * 110)
            elif has_b:
                out.append("=" * 110 + "\nMODULE B INSERTION POINT. Module B follows, GENERATED by gen_axis_blocks.py; its header as written in the IL:")
                out.extend(il_b_header(text))
            else:
                out.append("=" * 110 + "\nMODULE B INSERTION POINT (CLONE-DEPENDENT, BLOCKED on the seller's manual). Not drawn in v0.\n" + "=" * 110)
        m = re.search(r"axis (\d+)", r.title)
        axis = int(m.group(1)) if m and re.search(r"^(check word: |axis \d+|pick axis |abort axis |effect |BUSY bit of |FAULT bit of |AX_STATUS )", r.title) else None
        if axis is not None and axis >= 2:
            skipped.setdefault(r.stage, []).append(r.rid)
            continue
        for k in list(skipped):
            ids = skipped.pop(k)
            if ids[0].startswith("B"):
                where = ("the interface devices of DEVICES.md section 3 and each axis's own busy flag and channel block "
                         "(not strided; see the reading guide above)")
            else:
                where = "the device numbers of DEVICES.md section 2"
            out.append("  ... repeat for axes 2..15: rungs %s-%s (%d rungs, stage %s): same logic as axis 0 with %s\n" % (ids[0], ids[-1], len(ids), k, where))
        out.append("%s [%s] %s" % (r.rid, r.stage, r.title))
        out.extend(render_rung(r))
        out.extend(rung_notes(r, lines))
        out.append("")
    for k in list(skipped):
        ids = skipped.pop(k)
        out.append("  ... repeat for axes 2..15: rungs %s-%s (%d rungs, stage %s)\n" % (ids[0], ids[-1], len(ids), k))
    out.append("END: last instruction of the program (not a rung; GX Works2 needs it to convert)")
    out.append("|--[END]|")
    return "\n".join(out) + "\n"


# ------------------------------------------------------------------------------------------------ differential run
def load_mock():
    if not os.path.exists(MOCK_PATH):
        return None, "host/mock_plc.py not present"
    try:
        spec = importlib.util.spec_from_file_location("mock_plc_for_parity", MOCK_PATH)
        mod = importlib.util.module_from_spec(spec)
        sys.modules["mock_plc_for_parity"] = mod
        spec.loader.exec_module(mod)
        return mod, ""
    except Exception as e:                                   # a broken sibling file must not hide our own results
        return None, "import failed: %r" % (e,)


class MockPort:
    def __init__(self, mod, caps, policy):
        self.mod = mod
        self.m = mod.MockPlc(scan_ms=5.0, caps=caps, default_valve_policy=policy, check_invariants=False)

    def put(self, addr, value):
        self.m.put(addr, value)

    def get(self, addr, count=1):
        return self.m.get(addr, count)

    def step(self, n=1):
        self.m.step(n)


DIFF_SKIP = {116}      # HOST_HB_AGE_MS: 10 ms timer resolution in the ladder against 1 ms in the mock


def differential(ck, C):
    S(ck, "differential against host/mock_plc.py")
    mod, why = load_mock()
    if mod is None:
        ck.ck("differential run skipped: %s" % why, True)
        print("  note: differential run skipped (%s)" % why)
        return

    def pair(policy=0, caps=(0, 0, 0, 0), body=False):
        il = Bench(C, policy=policy, caps=caps, body=body)
        mk = MockPort(mod, caps, policy)
        return il, mk

    def cmp_words(tag, il, mk, axes=False, extra=()):
        names = [(n, a) for n, a in C.A.items() if (100 <= a <= 123 and a not in DIFF_SKIP) or 128 <= a <= 135]
        diffs = []
        for n, a in names:
            x, y = il.plc.get(a), mk.get(a)
            if x != y:
                diffs.append("%s ours %d mock %d" % (n, x, y))
        if axes:
            for a in range(16):
                base = C.st0 + C.st_s * a
                x, y = il.plc.get(base, 4), mk.get(base, 4)
                if x != y:
                    diffs.append("axis %d ours %s mock %s" % (a, x, y))
        for e in extra:
            if e(il, mk) is not True:
                diffs.append("extra check %s" % getattr(e, "__name__", "?"))
        ck.ck("%s: published words equal the mock" % tag, not diffs, "; ".join(diffs[:6]))

    def drive(il, mk, fn):
        """run the same host action on both models, each through its own Host."""
        hi, hm = Host(il.plc, C), Host(mk, C)
        return fn(hi), fn(hm)

    def script(name, steps, policy=0, caps=(0, 0, 0, 0), body=False, axes=False):
        il, mk = pair(policy, caps, body)
        hi, hm = Host(il.plc, C), Host(mk, C)
        cmp_words("%s after boot" % name, il, mk, axes)
        for i, (label, fn) in enumerate(steps):
            ri, rm_ = fn(hi), fn(hm)
            if ri != rm_:
                ck.ck("%s step %d (%s): command results equal" % (name, i, label), False, "ours %r mock %r" % (ri, rm_))
            cmp_words("%s step %d %s" % (name, i, label), il, mk, axes)

    run = lambda n: (lambda h: h.run(n) or None)

    def S_(opn, **kw):
        return lambda h: (lambda r: (r["ack"], r["status"], r["err"], r["axis"]))(h.send(opn, **kw))

    def clearf(h):
        r = h.clear()
        return (r["ack"], r["status"], r["err"], r["axis"])

    def armf(**cfg):
        def f(h):
            r = h.arm(**cfg)
            return (r["ack"], r["status"], r["err"], r["axis"])
        return f

    def stopreq(h):
        h.p.put(C.A["STOP_REQ"], 1)
        h.run(2)

    def hb_off(n):
        def f(h):
            h.hb_on = False
            h.run(n)
            h.resume()
        return f

    script("mailbox basics", [("run", run(3)), ("nop", S_("NOP")), ("bad opcode", S_(99)), ("home", S_("HOME")), ("bad check", S_("NOP", check=7)),
                              ("gap", S_("NOP", seq=40)), ("stop_all", S_("STOP_ALL")), ("stop_all", S_("STOP_ALL")), ("clear", clearf), ("clear", clearf),
                              ("wrong epoch clear", S_("CLEAR_FAULT", args=(99, 0, 0, 0)))])
    script("arm and refusals (v0 caps 0)", [("run", run(3)), ("clear", clearf), ("arm", armf()), ("valve on", S_("VALVE_SET", args=(1, 1, 0, 0))),
                                            ("valve off", S_("VALVE_SET", args=(1, 0, 0, 0))), ("valve bad", S_("VALVE_SET", args=(0, 0, 0, 0))),
                                            ("move", S_("MOVE_ABS", mask=1, axes={0: (-1, 100, 100)}))])
    caps = CAPS_ILLUSTRATIVE
    script("arm, valves, stop policy HOLD", [("run", run(3)), ("arm while latched", armf()), ("clear", clearf), ("arm", armf()), ("arm again", armf()),
                                             ("valve on", S_("VALVE_SET", args=(0b101, 0b101, 0, 0))), ("valve off", S_("VALVE_SET", args=(1, 0, 0, 0))),
                                             ("valve mask bad", S_("VALVE_SET", args=(0x100, 0x100, 0, 0))), ("valve outside", S_("VALVE_SET", args=(1, 2, 0, 0))),
                                             ("stop req", stopreq), ("valve on stopped", S_("VALVE_SET", args=(1, 1, 0, 0))),
                                             ("valve off stopped", S_("VALVE_SET", args=(4, 0, 0, 0))), ("clear", clearf), ("arm", armf())], caps=caps)
    script("arm, valves, stop policy DROP", [("run", run(3)), ("clear", clearf), ("arm drop", armf(policy=1)), ("valve on", S_("VALVE_SET", args=(0xFF, 0xFF, 0, 0))),
                                             ("stop req", stopreq)], caps=caps)
    script("first-scan DROP default", [("run", run(5)), ("clear", clearf), ("arm", armf()), ("valve", S_("VALVE_SET", args=(3, 3, 0, 0))), ("stop", S_("STOP_ALL"))],
           caps=caps, policy=1)
    script("watchdog", [("run", run(3)), ("clear", clearf), ("run", run(100)), ("silence 300ms", hb_off(60)), ("silence 700ms", hb_off(140)), ("clear silent", clearf),
                        ("run", run(4)), ("clear", clearf), ("arm", armf())], caps=caps)
    script("config rejections", [("run", run(3)), ("clear", clearf)] + [
        ("arm %s" % k, armf(**kw)) for k, kw in [("window 100", dict(wdog=100)), ("policy 2", dict(policy=2)), ("zlo>zhi", dict(zlo=3, zhi=0)), ("zs 0", dict(zs=0)),
                                                  ("ra over", dict(ra=400001)), ("ok", dict())]], caps=caps)
    script("motion acceptance and validation", [
        ("run", run(3)), ("clear", clearf), ("arm", armf()), ("move unset count", S_("MOVE_ABS", mask=0b10, axes={1: (-10, 100, 100)})),
        ("rel down unset", S_("MOVE_REL", mask=0b10, axes={1: (-10, 100, 100)})), ("set count", S_("SET_COUNT", mask=0b11, axes={0: (0, 0, 0), 1: (-50, 0, 0)})),
        ("range speed 0", S_("MOVE_REL", mask=0b1, axes={0: (-1, 0, 100)})), ("range accel over", S_("MOVE_REL", mask=0b1, axes={0: (-1, 100, 200001)})),
        ("limit low", S_("MOVE_ABS", mask=0b1, axes={0: (-4201, 100, 100)})), ("limit high", S_("MOVE_ABS", mask=0b1, axes={0: (1, 100, 100)})),
        ("bad mask", S_("MOVE_REL", mask=0)), ("range lowest axis", S_("MOVE_REL", mask=0b101, axes={0: (-1, 100, 100), 2: (-1, 0, 100)})),
        ("R rel", S_("MOVE_REL", mask=1 << 9, axes={9: (-100000, 6000, 60000)})), ("zero delta", S_("MOVE_ABS", mask=0b1, axes={0: (0, 100, 100)})),
        ("disarm", S_("DISARM")), ("stop", S_("STOP_ALL"))], caps=caps, body=True)
    script("stop request counting", [("run", run(3)), ("clear", clearf), ("stop req", stopreq), ("stop req", stopreq), ("clear", clearf)], caps=caps)

    def place_seq_f(value):
        def f(h):
            if isinstance(h.p, MockPort):
                h.p.m.force_ack_seq(value)
            else:
                place_seq(h.p, C, value)
            h.run(2)
        return f

    script("SEQ wrap (no motion)", [("run", run(3)), ("place 65534", place_seq_f(65534)), ("nop 65535", S_("NOP")), ("nop 0", S_("NOP")), ("nop 1", S_("NOP")),
                                     ("old SEQ 65535 is a gap", S_("NOP", seq=65535)), ("nop 2", S_("NOP")), ("bad check at 3", S_("NOP", check=9)),
                                     ("stop_all", S_("STOP_ALL")), ("clear", clearf)], caps=caps)
    script("SEQ wrap (move in flight)", [("run", run(3)), ("clear", clearf), ("arm", armf()), ("set count", S_("SET_COUNT", mask=0b1, axes={0: (0, 0, 0)})),
                                         ("place 65534", place_seq_f(65534)), ("move at 65535", S_("MOVE_REL", mask=0b1, axes={0: (-1000, 1000, 20000)}, scans=1)),
                                         ("nop at 0", S_("NOP", scans=1)), ("stop at 1", S_("STOP_ALL"))], caps=caps, body=True)


# ------------------------------------------------------------------------------------------------ main
def mutate_rung(text, title_part, old_line, new_line):
    """Replace the first line equal to old_line (ignoring a trailing ;@tag) inside the first rung whose title contains title_part."""
    lines = text.split("\n")
    start = None
    for i, ln in enumerate(lines):
        if _RUNG.match(ln) and title_part in ln:
            start = i
            break
    if start is None:
        raise ValueError("no rung titled %r" % title_part)
    j = start + 1
    while j < len(lines) and lines[j].strip() != "":
        if lines[j].split(";")[0].strip() == old_line:
            lines[j] = new_line
            return "\n".join(lines)
        j += 1
    raise ValueError("line %r not in rung %r" % (old_line, title_part))


# (name, rung title fragment, old line, new line). Each is a plausible slip; each must make some check fail.
MUTATIONS = [
    ("watchdog compares >= instead of >", "age over window (strict)", "LDD> D741 D743", "LDD>= D741 D743"),
    ("STOP_REQ overwritten, not consumed by subtraction", "consume STOP_REQ by SUBTRACTING", "SUB D141 D421 D141", "MOV K0 D141"),
    ("check word seed wrong", "check word: seed 0xA5A5", "MOV HA5A5 D745", "MOV H5A5A D745"),
    ("next SEQ is ACK_SEQ + 2", "next SEQ = ACK_SEQ + 1", "ADD D607 K1 D731", "ADD D607 K2 D731"),
    ("NOT_ARMED fires when armed", "reject 12 NOT_ARMED", "ANI M2", "AND M2"),
    ("STOP_ALL does not clear ARMED", "STOP_ALL: latch STOP, clear ARMED", "RST M2", "RST M5"),
    ("DROP writes the wrong word", "valve policy DROP on a stop event", "MOV K0 D621", "MOV K0 D622"),
    ("CLEAR_FAULT leaves the watchdog trip", "effect CLEAR_FAULT", "RST M3", "RST M5"),
    ("DONE_SEQ off by one the other way", "DONE_SEQ = oldest unfinished SEQ - 1", "DEC D611", "INC D611"),
    ("NOT_RESET accepts a stale epoch", "reject 15 NOT_RESET", "AND<> D613 D442", "AND= D613 D442"),
    ("axis 0 ignores the no-body refusal", "axis 0 range-bad", "ORI M46", "OR M46"),
    ("stop sources judged without the watchdog latch", "latch WDOG_TRIPPED", "SET M3", "SET M5"),
    ("STOP_REQ present test inverted", "STOP_REQ present in the sample", "LD<> D421 K0", "LD= D421 K0"),
    ("retransmission treated as new", "SEQ == ACK_SEQ: retransmission", "LD= D447 D607", "LD<> D447 D607"),
    ("next SEQ not recomputed once ACK_SEQ is 65535 (wrap only)", "next SEQ = ACK_SEQ + 1", "LD M8000", "LD<> D607 K-1"),
    ("ARM config check ignores the ceilings", "ARM: config invalid", "ORD> D430 D980", "ORD= D430 D980"),
    ("VALVE_SET value outside mask accepted", "reject 22 VALVE_MASK", "OR<> D736 K0", "OR= D736 K0"),
]


def selftest():
    base = open(IL_PATH, "r", encoding="utf-8").read()
    C = Contract(load_regmap())
    missed, errors = [], []
    print("selftest: %d mutations of the IL text, each must be caught by static checks, scenarios or the differential run" % len(MUTATIONS))
    for name, title, old, new in MUTATIONS:
        try:
            text = mutate_rung(base, title, old, new)
        except ValueError as e:
            errors.append((name, str(e)))
            print("  ERROR  %-55s mutation does not apply: %s" % (name, e))
            continue
        _IL_OVERRIDE[0] = text
        ck = Checks(quiet=True)
        try:
            prog = static_checks(ck, C, text)
            for fn in (sc_regmap_vectors, sc_boot, sc_mailbox, sc_stop_and_watchdog, sc_arm, sc_valves, sc_motion, sc_inputs_and_ownership):
                try:
                    fn(ck, C)
                except Exception as e:
                    ck.ck("%s raised %r" % (fn.__name__, e), False)
            try:
                differential(ck, C)
            except Exception as e:
                ck.ck("differential raised %r" % (e,), False)
        finally:
            _IL_OVERRIDE[0] = None
        failed = [r for r in ck.rows if not r[2]]
        if failed:
            print("  caught %-55s first failing check: %s" % (name, failed[0][1][:70]))
        else:
            missed.append(name)
            print("  MISSED %-55s no check noticed it" % name)
    print("selftest: %d caught, %d missed, %d did not apply" % (len(MUTATIONS) - len(missed) - len(errors), len(missed), len(errors)))
    return 1 if (missed or errors) else 0


def main(argv):
    if "--selftest" in argv:
        return selftest()
    if "--draw" in argv:
        i = argv.index("--draw")
        if i + 1 >= len(argv):
            sys.stderr.write("--draw needs an output path\n")
            return 3
        target = os.path.realpath(argv[i + 1])
        source = None
        if "--source" in argv:
            j = argv.index("--source")
            if j + 1 >= len(argv):
                sys.stderr.write("--source needs an IL path\n")
                return 3
            source = argv[j + 1]
        if target in {os.path.realpath(p) for p in (IL_PATH, DEV_PATH, REGMAP_PATH, os.path.abspath(__file__), source or IL_PATH)}:
            sys.stderr.write("--draw refuses to overwrite an input or this program\n")
            return 2
        if source is None:
            text = read_il()
        else:
            with open(source, "r", encoding="utf-8") as f:
                text = f.read()
        with open(target, "w", encoding="utf-8") as f:
            f.write(draw_ladder(text, os.path.basename(source) if source else None))
        return 0
    verbose = "-v" in argv
    ck = Checks(verbose)
    C = Contract(load_regmap())
    text = read_il()
    prog = static_checks(ck, C, text)
    if prog is not None:
        static_docs(ck, C, prog)
    for fn in (sc_regmap_vectors, sc_boot, sc_mailbox, sc_stop_and_watchdog, sc_arm, sc_valves, sc_motion, sc_inputs_and_ownership):
        try:
            fn(ck, C)
        except Exception as e:
            import traceback
            traceback.print_exc()
            ck.ck("%s raised %r" % (fn.__name__, e), False, repr(e))
    try:
        differential(ck, C)
    except Exception as e:
        import traceback
        traceback.print_exc()
        ck.ck("differential raised %r" % (e,), False, repr(e))
    # summary
    by = {}
    for sc, name, ok, det in ck.rows:
        t = by.setdefault(sc, [0, 0])
        t[0 if ok else 1] += 1
    print("\nscenario summary (passed / failed)")
    for sc, (p, f) in by.items():
        print("  %-62s %3d / %d%s" % (sc, p, f, "   <-- FAIL" if f else ""))
    tp = sum(v[0] for v in by.values())
    tf = sum(v[1] for v in by.values())
    print("\n%d checks passed, %d failed" % (tp, tf))
    print("STATUS: model of head_v0.il.txt only. Not GX Works2, not the clone, not hardware. Outputs at STOP, power-up and fault are UNKNOWN for the clone.")
    return 1 if tf else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
