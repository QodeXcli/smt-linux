#!/usr/bin/env python3
"""Does the STM32 firmware parse its received datagrams as ASCII text or as a
0xAA55 binary frame? Independent confirmation of the host-side finding in
docs/udp-protocol.md, read straight off Template.hex (fw.bin).

Signatures:
  ASCII digit parse : cmp #0x30 / #0x39 range, sub #0x30, then *10 (mov #10; mul,
                      or lsl #3 + add + lsl #1 shift-multiply)
  ASCII delimiters  : cmp #'-' '+' '.' ',' ' ' CR LF
  command letters   : cmp against 0x41..0x5A / 0x61..0x7A (esp. X Y Z A R)
  binary framing    : cmp #0xAA and cmp #0x55  (the legacy-report header)

Run after tools/hex2bin.py has produced fw.bin.
"""
import struct, collections
from capstone import *
from capstone.arm import *

img = open('fw.bin', 'rb').read(); BASE = 0x08000000
md = Cs(CS_ARCH_ARM, CS_MODE_THUMB | CS_MODE_MCLASS); md.detail = True

# linear sweep from just after the vector table (same start as fw_timers.py)
ins = []
o = 0x188
while o < len(img) - 1:
    got = False
    for i in md.disasm(img[o:], BASE + o):
        ins.append(i); o = i.address - BASE + i.size; got = True
    if not got:
        o += 2

def imm_of(i):
    """last immediate operand value, or None"""
    for op in reversed(i.operands):
        if op.type == ARM_OP_IMM:
            return op.imm
    return None

def ascii_tag(v):
    if v is None: return ''
    if 0x20 <= v < 0x7f:
        return " '%s'" % chr(v)
    return ''

# ---- 1. histogram of every cmp/cmn/subs immediate ----
cmp_imm = collections.Counter()
sub_imm = collections.Counter()
for i in ins:
    if i.mnemonic in ('cmp', 'cmn'):
        v = imm_of(i)
        if v is not None: cmp_imm[v] += 1
    if i.mnemonic in ('sub', 'subs') and '#' in i.op_str:
        v = imm_of(i)
        if v is not None: sub_imm[v] += 1

INTEREST = {0x30:"'0' digit-lo", 0x39:"'9' digit-hi", 0x2d:"'-' minus", 0x2b:"'+' plus",
            0x2e:"'.' dot", 0x2c:"',' comma", 0x20:"' ' space", 0x0d:'CR', 0x0a:'LF/10',
            0x3a:"':'", 0x3d:"'='", 0x0aa:'0xAA hdr!', 0x55:"0x55 hdr! / 'U'",
            0x58:"'X'", 0x59:"'Y'", 0x5a:"'Z'", 0x41:"'A'", 0x52:"'R'", 0x0d0a:'0x0D0A trailer!'}

print("=== cmp/cmn immediates that matter (ASCII vs binary framing) ===")
for v in sorted(set(list(INTEREST) + [k for k in cmp_imm if 0x20 <= k < 0x7f])):
    if v in cmp_imm:
        note = INTEREST.get(v, ascii_tag(v).strip() or '')
        print("  cmp #0x%02X  x%-3d  %s" % (v, cmp_imm[v], note))

print("\n=== the decisive binary-header check: is 0xAA and/or 0x55 ever compared? ===")
print("  cmp #0xAA : %d site(s)   cmp #0x55 : %d site(s)   (both>0 near RX => binary frame)"
      % (cmp_imm.get(0xAA, 0), cmp_imm.get(0x55, 0)))

# ---- 2. the atoi fingerprint: sub #0x30 sites, with context ----
print("\n=== 'sub #0x30' sites (ASCII-digit -> value) and surrounding context ===")
idx = {i.address: n for n, i in enumerate(ins)}
digit_sites = [n for n, i in enumerate(ins)
               if i.mnemonic in ('sub', 'subs') and imm_of(i) == 0x30]
if not digit_sites:
    print("  (none)")
for n in digit_sites:
    lo = max(0, n-4); hi = min(len(ins), n+6)
    print("  --- around 0x%08X ---" % ins[n].address)
    for k in range(lo, hi):
        i = ins[k]
        mark = ' <<<' if k == n else ''
        print("      %08X  %-7s %s%s" % (i.address, i.mnemonic, i.op_str, mark))

# ---- 3. multiply-by-10 (n*10 = accumulate decimal) ----
print("\n=== multiply-by-10 evidence (decimal accumulation) ===")
mul10 = 0
mov10 = [n for n, i in enumerate(ins) if i.mnemonic in ('mov', 'movs') and imm_of(i) == 10]
for n in mov10:
    for k in range(n+1, min(len(ins), n+4)):
        if ins[k].mnemonic in ('mul', 'muls'):
            mul10 += 1
            print("  mov #10 @0x%08X  ->  %s @0x%08X" % (ins[n].address, ins[k].mnemonic, ins[k].address))
            break
if not mul10:
    print("  no 'mov #10; mul' pair (decimal *10 may use shift-add: x*10 = (x<<3)+(x<<1))")

# ---- 4. command-letter compares (uppercase A-Z) ----
print("\n=== uppercase-letter compares (candidate command letters) ===")
letters = sorted(v for v in cmp_imm if 0x41 <= v <= 0x5a)
if letters:
    print("  " + "  ".join("'%s'x%d" % (chr(v), cmp_imm[v]) for v in letters))
else:
    print("  (none) -- note: single-letter dispatch may use a jump table, not cmp chains")

# ---- 5. ETH RX proximity: cmp-immediate sites within the ETH-referencing regions ----
def litof(i):
    if i.mnemonic.startswith('ldr') and 'pc' in i.op_str:
        j = i.op_str.rfind('#')
        if j > 0:
            try:
                a = (i.address + 4) & ~3
                return struct.unpack_from('<I', img, (a + int(i.op_str[j+1:].strip(']'), 0)) - BASE)[0]
            except Exception:
                return None
eth_sites = [n for n, i in enumerate(ins) if litof(i) in (0x40028000, 0x40029000)]
print("\n=== ASCII-relevant compares within +/-120 instructions of an ETH_MAC/ETH_DMA ref ===")
near = collections.Counter()
for e in eth_sites:
    for k in range(max(0, e-120), min(len(ins), e+120)):
        i = ins[k]
        if i.mnemonic in ('cmp', 'cmn'):
            v = imm_of(i)
            if v is not None and (0x20 <= v < 0x7f or v in (0x0d, 0x0a, 0xaa, 0x55)):
                near[v] += 1
for v, c in sorted(near.items()):
    print("  cmp #0x%02X x%-3d %s" % (v, c, INTEREST.get(v, ascii_tag(v).strip())))
if not near:
    print("  (RX byte comparisons are likely in a helper called from the ISR, not inline)")

# ---- 6. MOVW/MOVT framing-constant scan (to the ADC-analysis standard) ----
print("\n=== MOVW/MOVT immediates == 0xAA55 / 0x55AA (constants that never appear as bytes) ===")
mm = 0
for i in ins:
    if i.mnemonic in ('movw', 'movt'):
        v = imm_of(i)
        if v in (0xAA55, 0x55AA):
            print("  %08X %-6s %s" % (i.address, i.mnemonic, i.op_str)); mm += 1
print("  MOVW/MOVT 0xAA55/0x55AA hits:", mm,
      "(0 + cmp #0xAA=0 + no AA/55 bytes => no 0xAA55 frame, MOVW/MOVT-proof)")

# ---- 7. USART1 vs motion-dispatch: which ASCII consumer drives hardware? ----
def litval(i):
    if i.mnemonic.startswith('ldr') and 'pc' in i.op_str:
        j = i.op_str.rfind('#')
        if j > 0:
            try:
                a = (i.address + 4) & ~3
                return struct.unpack_from('<I', img, (a + int(i.op_str[j+1:].strip(']'), 0)) - BASE)[0]
            except Exception:
                return None
def vec(irq): return struct.unpack_from('<I', img, (16 + irq) * 4)[0]
print("\n=== USART1 (IRQ37) handler: is it an echo console? ===")
h = vec(37) & ~1
periph = [litval(i) for i in md.disasm(img[h-BASE:h-BASE+40*4], h)]
u = sum(1 for v in periph if v is not None and 0x40011000 <= v < 0x40011400)
print("  handler @0x%08X touches USART1 regs %d time(s) in first 40 insns" % (h, u),
      "-> read DR + echo (serial console)" if u else "")
print("\nInterpretation: the letter-dispatch function drives GPIO + TIM9/TIM10 (it moves")
print("the machine); the USART1 handler only echoes. Distinct consumers -- see udp-protocol.md 8.4")
