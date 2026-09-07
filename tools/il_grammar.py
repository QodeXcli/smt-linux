#!/usr/bin/env python3
"""Recover the *structure* of the controller command grammar from DSznkj12T.exe.

The host builds each UDP command as an ASCII string: a 2-char command code, a signed
integer value, and one or more axis/field letters, concatenated and handed to sendxy
(port 1000) or sendza (port 2000). Every string literal (the codes and letters) is
ConfuserEx-encrypted, so it is read here only as an opaque *string id* = `A ^ B` from
the `ldc.i4 A; ldc.i4 B; xor; call <decryptor>` idiom, never as text.

Text is recovered only by CORRELATION with captured commands:
  - captured `20-36x158y` == "20" + -36 + "x" + 158 + "y"  anchors three ids.
  - captured `00100y`     == "00" + 100 + "y"              anchors the "00" code.

What this proves (see docs/udp-protocol.md §10): all motion commands share one shape,
Z/R (port 2000) reuse it with different — undecryptable — letters, so Z's `00<v>z`
inference is structurally sound and R is a distinct letter that needs a capture.

Usage: python3 tools/il_grammar.py DSznkj12T.exe
"""
import sys

sys.argv = ['ilx', sys.argv[1] if len(sys.argv) > 1 else 'DSznkj12T.exe']
_src = open('tools/il_extract.py').read()
_g = {'__name__': 'ilx'}
exec(_src[:_src.index('# ---- scan all methods ----')], _g)
get_body, disasm2, methods = _g['get_body'], _g['disasm2'], _g['methods']

# Labels fixed by correlating the IL with captured commands.
LABEL = {
    0x000026dc: '"20"',   # combined-move code, from 20-36x158y
    0x00002398: '"x"',    # X letter, from 20-36x158y
    0x000026e4: '"y"',    # Y letter, from 20-36x158y
    0x0000291a: '"00"',   # jog/move code, from 00100y and its dominance as a prefix
}
def lab(sid):
    return LABEL.get(sid, 'S%08x' % sid)

SENDXY, SENDZA = 'GndrwGNhW', 'USOecAvZC'  # port 1000, port 2000

def command_sigs(ops):
    """The ordered (string-id | number) tokens in the ~45 ops before each send call."""
    out = []
    for i, (_pc, nm, a) in enumerate(ops):
        if nm in ('call', 'callvirt') and (SENDXY in a or SENDZA in a):
            port = 1000 if SENDXY in a else 2000
            toks, last = [], []
            for _pc2, nm2, a2 in ops[max(0, i - 45):i]:
                if nm2 == 'ldc.i4':
                    try:
                        last.append(int(a2))
                    except ValueError:
                        last.append(None)
                    last = last[-2:]
                elif nm2 == 'xor' and len(last) == 2 and None not in last:
                    toks.append(('S', (last[0] ^ last[1]) & 0xFFFFFFFF))
                    last = []
                elif nm2 in ('call', 'callvirt') and ('Int32::ToString' in a2 or 'Double::ToString' in a2):
                    toks.append(('N',))
            if toks:
                out.append((port, tuple(toks)))
    return out

from collections import Counter
sigs = Counter()
for _rid, rva, _name, _sig in methods:
    if not rva:
        continue
    il = get_body(rva)
    if not il:
        continue
    for port, toks in command_sigs(disasm2(il)):
        sigs[(port, toks)] += 1

def render(toks):
    return ' '.join('N' if t[0] == 'N' else lab(t[1]) for t in toks)

for port in (1000, 2000):
    rows = sorted(((t, c) for (p, t), c in sigs.items() if p == port and any(x[0] == 'N' for x in t)),
                  key=lambda z: -z[1])
    print('=== port %d value-bearing command shapes (top 12) ===' % port)
    for t, c in rows[:12]:
        print('  x%-2d  %s' % (c, render(t)))
    print()

print('Anchored ids:', ', '.join('%s=0x%x' % (v, k) for k, v in LABEL.items()))
print('All other S######## ids are ConfuserEx-encrypted string literals: not decryptable')
print('statically. Z/R letters (port 2000) are among them -> need a :2000 capture.')
