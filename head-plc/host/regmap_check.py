#!/usr/bin/env python3
"""regmap_check.py: validator for head-plc/regmap.json (the register contract, HRI v1).

STATUS: PROPOSAL tooling. This file checks a JSON document. It was not run against any PLC and
says nothing about the real board. Nothing in it is CLONE-DEPENDENT: it only checks that the
contract is internally consistent.

Run:   python3 -I regmap_check.py [path/to/regmap.json]     (default: ../regmap.json)
       python3 -I regmap_check.py --selftest                 (prove the checks can fail)
       python3 -I regmap_check.py --print-layout-id          (value for contract.layout_id)

Exit code 0 only when every check passes. Standard library only.

Reuse: with `python3 -I` the script directory is NOT on sys.path, so another script that wants
`flatten`, `check_word` or `layout_id` loads this file by path:
    import importlib.util
    spec = importlib.util.spec_from_file_location("regmap_check", PATH_TO_THIS_FILE)
    rc = importlib.util.module_from_spec(spec); spec.loader.exec_module(rc)

What it fails on (the brief's list first):
  - overlapping addresses (word level, arrays expanded)
  - addresses outside D100-D399 (and anything at D8000 or above)
  - a register or field with no width, or a width that disagrees with its type
  - duplicate opcodes (code or name)
  plus: duplicate names and codes in every table, unassigned words inside D100-D399 (every word
  must be a register or an explicit reserved range), SEQ not the last word of the mailbox, a
  wrong layout_id, a wrong check-word test vector, the boot counter outside the latched class
  range, read/write groups over 32 words (the MC 1E cap) or touching the wrong owner's words,
  dangling references (opcode errors, register names, enum or bit-field refs).
"""
import copy
import json
import os
import sys

HARD_LO = 100          # first D register the contract may use
HARD_HI = 399          # last D register the contract may use
SPECIAL_FROM = 8000    # D8000 and above are clone special registers: never touched
MAX_GROUP_WORDS = 32   # MC 1E per-command cap (PRECEDENT); Modbus allows 125

TYPE_WIDTH = {"u16": 1, "i16": 1, "bits": 1, "enum": 1, "u32": 2, "i32": 2}
ACCESS_VALUES = {"plc", "host", "host_any", "reserved"}
WRITERS = {
    "plc": {"ladder"},
    "host": {"request_thread", "link_worker"},
    "host_any": {"any_host_connection"},
    "reserved": {"none"},
}
OPCODE_STATUS = {"DEFINED", "RESERVED"}
OPCODE_GATES = {"always", "arm_preconditions", "clear_preconditions", "armed", "valve", "reserved"}
ENUM_TABLES = ("ack_status", "stop_cause", "fault_code", "valve_policy")


# ----------------------------------------------------------------------------- reference algorithms
def check_word(words):
    """The contract's check word: 16-bit seeded sum. Seed 0xA5A5, add every word mod 65536.

    It detects EVERY single-word difference (adding mod 2^16 is a bijection per word). A tear that
    changes several words is missed only when the changes cancel (about 1 in 65536 for unrelated
    payloads). It is a torn-write guard, not authentication."""
    s = 0xA5A5
    for w in words:
        s = (s + (int(w) & 0xFFFF)) & 0xFFFF
    return s


def crc16_ccitt(data):
    """CRC-16/CCITT-FALSE: poly 0x1021, init 0xFFFF, no reflection, no final xor."""
    crc = 0xFFFF
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


# ----------------------------------------------------------------------------- loading and flattening
def load(path):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def _width_of(entry):
    """Width in words, or None when missing (reported by validate, never guessed here)."""
    w = entry.get("width")
    return w if isinstance(w, int) and not isinstance(w, bool) else None


def flatten(rm):
    """Expand registers, reserved ranges and arrays into one list of word-owning items.

    Each item: name, addr, width, type, access, writer, source ('register'|'reserved'|'array'),
    plus the original entry under 'entry'. Missing or odd data is passed through as found so that
    validate() can report it; this function only raises on a structural error it cannot pass on."""
    out = []
    for e in rm.get("registers", []):
        out.append({"name": e.get("name"), "addr": e.get("addr"), "width": _width_of(e),
                    "type": e.get("type"), "access": e.get("access"), "writer": e.get("writer"),
                    "source": "register", "entry": e})
    for e in rm.get("reserved", []):
        out.append({"name": e.get("name"), "addr": e.get("addr"), "width": _width_of(e),
                    "type": "reserved", "access": "reserved", "writer": "none",
                    "source": "reserved", "entry": e})
    for arr in rm.get("arrays", []):
        base, stride, count = arr.get("base"), arr.get("stride"), arr.get("count")
        if not all(isinstance(x, int) for x in (base, stride, count)):
            out.append({"name": arr.get("name"), "addr": None, "width": None, "type": None,
                        "access": arr.get("access"), "writer": arr.get("writer"),
                        "source": "array-bad", "entry": arr})
            continue
        names = arr.get("index_names") or [str(i) for i in range(count)]
        for i in range(count):
            label = names[i] if i < len(names) else str(i)
            for fld in arr.get("fields", []):
                off = fld.get("offset", 0)
                out.append({"name": "%s[%d].%s" % (arr.get("name"), i, fld.get("name")),
                            "addr": base + stride * i + off if isinstance(off, int) else None,
                            "width": _width_of(fld), "type": fld.get("type"),
                            "access": arr.get("access"), "writer": arr.get("writer"),
                            "source": "array", "label": label, "entry": fld})
    return out


def canonical_layout(rm):
    """Text the layout_id is a CRC of: every word-owning item, opcode and code table, sorted."""
    lines = []
    for it in sorted(flatten(rm), key=lambda x: (x["addr"] if isinstance(x["addr"], int) else -1, str(x["name"]))):
        lines.append("R %s %s %s %s" % (it["name"], it["addr"], it["width"], it["type"]))
    for op in sorted(rm.get("opcodes", []), key=lambda x: x.get("code", -1)):
        lines.append("O %s %s" % (op.get("name"), op.get("code")))
    for e in sorted(rm.get("errors", []), key=lambda x: x.get("code", -1)):
        lines.append("E %s %s" % (e.get("name"), e.get("code")))
    for tbl in ENUM_TABLES:
        for e in sorted(rm.get("enums", {}).get(tbl, []), key=lambda x: x.get("code", -1)):
            lines.append("N %s.%s %s" % (tbl, e.get("name"), e.get("code")))
    for fld, bits in sorted(rm.get("bitfields", {}).items()):
        for b in sorted(bits, key=lambda x: x.get("bit", -1)):
            lines.append("B %s.%s %s" % (fld, b.get("name"), b.get("bit")))
    return "\n".join(lines)


def layout_id(rm):
    return crc16_ccitt(canonical_layout(rm).encode("utf-8"))


# ----------------------------------------------------------------------------- validation
def _dups(items, what, errs):
    seen = {}
    for x in items:
        if x in seen:
            errs.append("duplicate %s: %r" % (what, x))
        seen[x] = True


def _ranges(words):
    """Collapse a sorted list of ints into 'D<a>-D<b>' strings."""
    out, start, prev = [], None, None
    for w in words:
        if start is None:
            start = prev = w
        elif w == prev + 1:
            prev = w
        else:
            out.append((start, prev)); start = prev = w
    if start is not None:
        out.append((start, prev))
    return ", ".join("D%d" % a if a == b else "D%d-D%d" % (a, b) for a, b in out)


def validate(rm):
    """Return a list of error strings. Empty list means the contract is consistent."""
    errs = []
    items = flatten(rm)

    # ---- top level
    if rm.get("schema") != "head-plc-regmap/1":
        errs.append("schema must be 'head-plc-regmap/1', got %r" % rm.get("schema"))
    dev = rm.get("device", {})
    if dev.get("d_lo") != HARD_LO or dev.get("d_hi") != HARD_HI:
        errs.append("device.d_lo/d_hi must be %d/%d" % (HARD_LO, HARD_HI))
    if dev.get("word32_order") != "low_word_first":
        errs.append("device.word32_order must be 'low_word_first'")

    # ---- per item: name, width, type, access, range
    names = []
    for it in items:
        nm = it["name"]
        if not isinstance(nm, str) or not nm:
            errs.append("an entry has no name (addr %r)" % it["addr"]); continue
        names.append(nm)
        if it["source"] == "array-bad":
            errs.append("array %s needs integer base, stride and count" % nm); continue
        if not isinstance(it["addr"], int):
            errs.append("%s: missing or non-integer addr" % nm); continue
        if it["width"] is None:
            errs.append("%s: missing width" % nm); continue
        if it["width"] < 1:
            errs.append("%s: width must be >= 1" % nm); continue
        if it["source"] != "reserved":
            if it["type"] not in TYPE_WIDTH:
                errs.append("%s: unknown type %r" % (nm, it["type"]))
            elif TYPE_WIDTH[it["type"]] != it["width"]:
                errs.append("%s: width %d disagrees with type %s (%d)" % (nm, it["width"], it["type"], TYPE_WIDTH[it["type"]]))
            if it["access"] not in ACCESS_VALUES or it["access"] == "reserved":
                errs.append("%s: bad access %r" % (nm, it["access"]))
            elif it["writer"] not in WRITERS[it["access"]]:
                errs.append("%s: writer %r not allowed for access %r" % (nm, it["writer"], it["access"]))
        last = it["addr"] + it["width"] - 1
        if it["addr"] >= SPECIAL_FROM or last >= SPECIAL_FROM:
            errs.append("%s: D%d is in the special-register area (D%d and above)" % (nm, it["addr"], SPECIAL_FROM))
        elif it["addr"] < HARD_LO or last > HARD_HI:
            errs.append("%s: D%d-D%d outside D%d-D%d" % (nm, it["addr"], last, HARD_LO, HARD_HI))
    _dups(names, "name", errs)

    # ---- overlap and coverage (word level)
    owner = {}
    for it in items:
        if not isinstance(it["addr"], int) or not isinstance(it["width"], int) or it["width"] < 1:
            continue
        for w in range(it["addr"], it["addr"] + it["width"]):
            if w in owner:
                errs.append("overlap at D%d: %s and %s" % (w, owner[w], it["name"]))
            else:
                owner[w] = it["name"]
    missing = [w for w in range(HARD_LO, HARD_HI + 1) if w not in owner]
    if missing:
        errs.append("unassigned words (make each a register or a reserved range): %s" % _ranges(missing))

    by_name = {it["name"]: it for it in items if isinstance(it["name"], str)}

    # ---- every non-reserved register: default; constants; refs
    regs = {e.get("name"): e for e in rm.get("registers", [])}
    bitfields = rm.get("bitfields", {})
    enums = rm.get("enums", {})
    for nm, e in regs.items():
        if e.get("no_first_scan_init"):
            continue
        if "default" not in e or not isinstance(e["default"], int) or isinstance(e["default"], bool):
            errs.append("%s: needs an integer default (or no_first_scan_init)" % nm)
    for it in items:
        if it["source"] == "array":
            fld = it["entry"]
            if "default" not in fld or not isinstance(fld["default"], int):
                errs.append("%s: array field needs an integer default" % it["name"])
    for owner_entry in list(rm.get("registers", [])) + [f for a in rm.get("arrays", []) for f in a.get("fields", [])]:
        ref = owner_entry.get("ref")
        if ref is None:
            continue
        kind, _, key = ref.partition(":")
        if kind == "bitfield" and key not in bitfields:
            errs.append("%s: ref to unknown bitfield %r" % (owner_entry.get("name"), key))
        elif kind == "enum" and key not in enums:
            errs.append("%s: ref to unknown enum %r" % (owner_entry.get("name"), key))
        elif kind not in ("bitfield", "enum"):
            errs.append("%s: bad ref %r" % (owner_entry.get("name"), ref))

    # ---- bit fields and enums
    for fname, bits in bitfields.items():
        _dups([b.get("bit") for b in bits], "bit number in %s" % fname, errs)
        _dups([b.get("name") for b in bits], "bit name in %s" % fname, errs)
        for b in bits:
            if not isinstance(b.get("bit"), int) or not 0 <= b["bit"] <= 15:
                errs.append("bitfield %s.%s: bit must be 0..15" % (fname, b.get("name")))
    for tname in ENUM_TABLES:
        tbl = enums.get(tname)
        if tbl is None:
            errs.append("enums.%s missing" % tname); continue
        _dups([e.get("code") for e in tbl], "code in enums.%s" % tname, errs)
        _dups([e.get("name") for e in tbl], "name in enums.%s" % tname, errs)
        for e in tbl:
            if not isinstance(e.get("code"), int) or not 0 <= e["code"] <= 0xFFFF:
                errs.append("enums.%s.%s: code must fit 16 bits" % (tname, e.get("name")))

    # ---- errors
    errtbl = rm.get("errors", [])
    _dups([e.get("code") for e in errtbl], "error code", errs)
    _dups([e.get("name") for e in errtbl], "error name", errs)
    err_names = {e.get("name") for e in errtbl}
    if not any(e.get("code") == 0 and e.get("name") == "OK" for e in errtbl):
        errs.append("errors must define code 0 as OK")
    for e in errtbl:
        if not isinstance(e.get("code"), int) or not 0 <= e["code"] <= 0xFFFF:
            errs.append("error %s: code must fit 16 bits" % e.get("name"))

    # ---- opcodes
    ops = rm.get("opcodes", [])
    _dups([o.get("code") for o in ops], "opcode code", errs)
    _dups([o.get("name") for o in ops], "opcode name", errs)
    for o in ops:
        nm = o.get("name")
        if not isinstance(o.get("code"), int) or not 0 <= o["code"] <= 0xFFFF:
            errs.append("opcode %s: code must fit 16 bits" % nm)
        for k in ("name", "code", "status", "gate", "effect"):
            if k not in o:
                errs.append("opcode %s: missing %s" % (nm, k))
        if o.get("status") not in OPCODE_STATUS:
            errs.append("opcode %s: bad status %r" % (nm, o.get("status")))
        if o.get("gate") not in OPCODE_GATES:
            errs.append("opcode %s: bad gate %r" % (nm, o.get("gate")))
        if (o.get("status") == "RESERVED") != (o.get("gate") == "reserved"):
            errs.append("opcode %s: RESERVED status and 'reserved' gate must go together" % nm)
        for en in o.get("errors", []):
            if en not in err_names:
                errs.append("opcode %s: unknown error %r" % (nm, en))
        for a in o.get("args", []):
            if a.get("reg") not in regs:
                errs.append("opcode %s: arg register %r is not a register" % (nm, a.get("reg")))
    by_op = {o.get("name"): o for o in ops}
    if by_op.get("NOP", {}).get("code") != 0:
        errs.append("opcode NOP must have code 0 (a zeroed mailbox is a NOP)")
    if by_op.get("HOME", {}).get("status") != "RESERVED":
        errs.append("opcode HOME must exist and be RESERVED")
    for needed in ("NOP", "ARM", "DISARM", "STOP_ALL", "CLEAR_FAULT", "MOVE_ABS", "MOVE_REL", "SET_COUNT", "VALVE_SET", "HOME"):
        if needed not in by_op:
            errs.append("opcode %s missing" % needed)

    # ---- mailbox: SEQ is the last word, check word next to it, block contiguous
    mb = rm.get("mailbox", {})
    try:
        payload = [by_name[n] for n in mb["payload"]]
        seq, chk = by_name[mb["seq"]], by_name[mb["check"]]
        addrs = [p["addr"] for p in payload] + [chk["addr"]]
        top = max(addrs)
        if seq["addr"] != top + 1:
            errs.append("mailbox: SEQ (D%d) must be the word right after the last payload/check word (D%d)" % (seq["addr"], top))
        block = sorted(addrs + [seq["addr"]])
        if block != list(range(block[0], block[0] + len(block))):
            errs.append("mailbox: payload, check and SEQ must be one contiguous block")
        if chk["addr"] != top:
            errs.append("mailbox: the check word must be the last word before SEQ")
        for p in payload + [chk, seq]:
            if p["access"] != "host":
                errs.append("mailbox word %s must be host-written" % p["name"])
    except (KeyError, TypeError) as ex:
        errs.append("mailbox section incomplete or names unknown register: %r" % (ex,))

    # ---- check word vectors
    cw = rm.get("check_word", {})
    if not cw.get("vectors"):
        errs.append("check_word.vectors missing")
    for v in cw.get("vectors", []):
        got = check_word(v.get("words", []))
        if got != v.get("check"):
            errs.append("check_word vector %r: expected %r, algorithm gives %d" % (v.get("name"), v.get("check"), got))

    # ---- layout id
    contract = rm.get("contract", {})
    want = layout_id(rm)
    if contract.get("layout_id") != want:
        errs.append("contract.layout_id is %r, the layout hashes to %d (use --print-layout-id)" % (contract.get("layout_id"), want))
    lid = regs.get("LAYOUT_ID")
    if lid is not None and lid.get("default") != contract.get("layout_id"):
        errs.append("register LAYOUT_ID default must equal contract.layout_id")
    for nm, key in (("IF_MAGIC", "magic"), ("IF_VERSION", "version")):
        r = regs.get(nm)
        if r is not None and r.get("default") != contract.get(key):
            errs.append("register %s default must equal contract.%s" % (nm, key))

    # ---- retention: boot counter in the latched class range
    lat = dev.get("latched_class_range", {})
    bc = by_name.get("BOOT_COUNT_LATCHED")
    if bc is None:
        errs.append("BOOT_COUNT_LATCHED missing")
    elif isinstance(bc["addr"], int) and not (lat.get("lo", 1 << 30) <= bc["addr"] <= lat.get("hi", -1)):
        errs.append("BOOT_COUNT_LATCHED D%d is outside the latched class range D%s-D%s" % (bc["addr"], lat.get("lo"), lat.get("hi")))

    # ---- groups
    for gkind, wanted in (("read_groups", None), ("write_groups", {"host", "host_any"})):
        for g in rm.get(gkind, []):
            lo, n = g.get("addr"), g.get("words")
            if not isinstance(lo, int) or not isinstance(n, int) or n < 1:
                errs.append("%s %s: needs integer addr and words" % (gkind, g.get("name"))); continue
            if n > MAX_GROUP_WORDS:
                errs.append("%s %s: %d words exceeds the %d-word cap" % (gkind, g.get("name"), n, MAX_GROUP_WORDS))
            if lo < HARD_LO or lo + n - 1 > HARD_HI:
                errs.append("%s %s: outside D%d-D%d" % (gkind, g.get("name"), HARD_LO, HARD_HI))
            if wanted is not None:
                for w in range(lo, lo + n):
                    nm = owner.get(w)
                    it = by_name.get(nm)
                    if it is None or it["access"] not in wanted:
                        errs.append("write group %s touches D%d (%s) which the host does not own" % (g.get("name"), w, nm)); break
    _dups([g.get("name") for g in rm.get("read_groups", [])], "read group name", errs)
    _dups([g.get("name") for g in rm.get("write_groups", [])], "write group name", errs)

    # ---- gating matrix: every opcode has a row, every cell is accept, accept* or reject:<known error>
    gmx = rm.get("gating_matrix", {})
    for o in ops:
        rows = [k for k in gmx if k == o.get("name") or k.startswith("%s (" % o.get("name"))]
        if not rows:
            errs.append("gating_matrix has no row for opcode %s" % o.get("name"))
    for row, cells in gmx.items():
        if set(cells) != {"stop_latched", "wdog_tripped", "idle", "armed"}:
            errs.append("gating_matrix row %r must have exactly stop_latched, wdog_tripped, idle, armed" % row)
        for st, v in cells.items():
            if v in ("accept", "accept*"):
                continue
            if not (isinstance(v, str) and v.startswith("reject:") and v[7:] in err_names):
                errs.append("gating_matrix %r/%s: bad cell %r" % (row, st, v))

    # ---- timing
    t = rm.get("timing", {})
    try:
        if t["wdog_min_ms"] < 2 * t["host_hb_period_ms"]:
            errs.append("timing: wdog_min_ms must be >= 2 x host_hb_period_ms")
        if not t["wdog_min_ms"] <= t["wdog_default_ms"] <= t["wdog_max_ms"]:
            errs.append("timing: wdog_default_ms must lie in [wdog_min_ms, wdog_max_ms]")
        if t["wdog_max_ms"] > 0xFFFF:
            errs.append("timing: wdog_max_ms must fit 16 bits")
        cfg = regs.get("CFG_WDOG_MS", {})
        if cfg.get("default") != t["wdog_default_ms"]:
            errs.append("CFG_WDOG_MS default must equal timing.wdog_default_ms")
        act = regs.get("ACTIVE_WDOG_MS", {})
        if act.get("default") != t["wdog_default_ms"]:
            errs.append("ACTIVE_WDOG_MS default must equal timing.wdog_default_ms")
    except KeyError as ex:
        errs.append("timing missing key %s" % ex)

    # ---- policy defaults agree
    try:
        if regs["CFG_VALVE_POLICY"]["default"] != regs["ACTIVE_VALVE_POLICY"]["default"]:
            errs.append("CFG_VALVE_POLICY and ACTIVE_VALVE_POLICY must share one default")
        if regs["CFG_Z_LIMIT_LO"]["default"] > regs["CFG_Z_LIMIT_HI"]["default"]:
            errs.append("CFG_Z_LIMIT_LO default must be <= CFG_Z_LIMIT_HI default")
    except KeyError as ex:
        errs.append("missing register %s" % ex)
    return errs


# ----------------------------------------------------------------------------- self test
def _mutations(rm):
    """(label, mutated regmap, substring the error list must contain)."""
    def clone():
        return copy.deepcopy(rm)

    def reg(m, name):
        return next(r for r in m["registers"] if r["name"] == name)

    cases = []
    m = clone(); reg(m, "PLC_HB")["addr"] = reg(m, "IF_MAGIC")["addr"]
    cases.append(("overlapping addresses", m, "overlap"))
    m = clone(); m["registers"][0]["addr"] = 99
    cases.append(("address below D100", m, "outside"))
    m = clone(); reg(m, "MB_SEQ")["addr"] = 400
    cases.append(("address above D399", m, "outside"))
    m = clone(); reg(m, "CFG_WDOG_MS")["addr"] = 8010
    cases.append(("address in D8000+", m, "special-register"))
    m = clone(); del reg(m, "STATE")["width"]
    cases.append(("missing width", m, "missing width"))
    m = clone(); del m["arrays"][0]["fields"][0]["width"]
    cases.append(("missing width in an array field", m, "missing width"))
    m = clone(); reg(m, "CFG_Z_LIMIT_LO")["width"] = 1
    cases.append(("width disagrees with type", m, "disagrees"))
    m = clone(); m["opcodes"][2]["code"] = m["opcodes"][1]["code"]
    cases.append(("duplicate opcode code", m, "duplicate opcode code"))
    m = clone(); m["opcodes"][2]["name"] = m["opcodes"][1]["name"]
    cases.append(("duplicate opcode name", m, "duplicate opcode name"))
    m = clone(); m["errors"][3]["code"] = m["errors"][2]["code"]
    cases.append(("duplicate error code", m, "duplicate error code"))
    m = clone(); m["reserved"].pop()
    cases.append(("unassigned word", m, "unassigned"))
    m = clone(); reg(m, "MB_SEQ")["addr"], reg(m, "MB_CHECK")["addr"] = reg(m, "MB_CHECK")["addr"], reg(m, "MB_SEQ")["addr"]
    cases.append(("SEQ not last in the mailbox", m, "mailbox"))
    m = clone(); m["contract"]["layout_id"] ^= 1
    cases.append(("wrong layout_id", m, "layout_id"))
    m = clone(); m["check_word"]["vectors"][0]["check"] ^= 1
    cases.append(("wrong check-word vector", m, "check_word vector"))
    m = clone(); reg(m, "BOOT_COUNT_LATCHED")["addr"] = 150
    cases.append(("boot counter outside latched range", m, "latched class range"))
    m = clone(); m["read_groups"][0]["words"] = 33
    cases.append(("read group over 32 words", m, "cap"))
    m = clone(); m["write_groups"][0]["addr"] = reg(m, "PLC_HB")["addr"]
    cases.append(("write group over a PLC word", m, "does not own"))
    m = clone(); m["opcodes"][0]["errors"] = ["NO_SUCH_ERROR"]
    cases.append(("opcode names an unknown error", m, "unknown error"))
    m = clone(); m["registers"].append(dict(m["registers"][0]))
    cases.append(("duplicate register name", m, "duplicate name"))
    m = clone(); m["gating_matrix"]["ARM"]["idle"] = "reject:NO_SUCH"
    cases.append(("gating cell names an unknown error", m, "bad cell"))
    return cases


def selftest(rm):
    base = validate(rm)
    if base:
        print("selftest: the unmodified regmap already fails:")
        for e in base:
            print("  - " + e)
        return 1
    bad = 0
    for label, mutated, needle in _mutations(rm):
        errs = validate(mutated)
        hit = [e for e in errs if needle in e]
        status = "caught" if hit else "MISSED"
        print("  %-40s %s%s" % (label, status, "" if hit else "   (errors: %r)" % errs[:2]))
        bad += 0 if hit else 1
    print("selftest: %d mutation(s) not caught" % bad if bad else "selftest: all mutations caught")
    return 1 if bad else 0


# ----------------------------------------------------------------------------- main
def summary(rm):
    items = flatten(rm)
    words = sum(it["width"] for it in items if isinstance(it["width"], int))
    res = sum(it["width"] for it in items if it["source"] == "reserved" and isinstance(it["width"], int))
    return ("%d word-owning items, %d of %d words assigned (%d of them reserved), %d opcodes, %d error codes, layout_id 0x%04X"
            % (len(items), words, HARD_HI - HARD_LO + 1, res, len(rm.get("opcodes", [])), len(rm.get("errors", [])), layout_id(rm)))


def main(argv):
    args = [a for a in argv[1:] if not a.startswith("--")]
    flags = {a for a in argv[1:] if a.startswith("--")}
    path = args[0] if args else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "regmap.json")
    rm = load(path)
    if "--print-layout-id" in flags:
        print(layout_id(rm))
        return 0
    if "--selftest" in flags:
        return selftest(rm)
    errs = validate(rm)
    if errs:
        print("FAIL %s: %d error(s)" % (os.path.normpath(path), len(errs)))
        for e in errs:
            print("  - " + e)
        return 1
    print("OK %s" % os.path.normpath(path))
    print("  " + summary(rm))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
