#!/usr/bin/env python3
"""Intel HEX -> flat binary, for Template.hex (STM32 flash image at 0x08000000).

    python3 tools/hex2bin.py legacy/workspace_smt/Template.hex fw.bin
"""
import struct, sys

def parse(path):
    mem, base = {}, 0
    for line in open(path):
        line = line.strip()
        if not line.startswith(':'):
            continue
        b = bytes.fromhex(line[1:])
        n, addr, rt, data = b[0], (b[1] << 8) | b[2], b[3], b[4:4 + b[0]]
        if rt == 0:
            for i, v in enumerate(data):
                mem[base + addr + i] = v
        elif rt == 4:
            base = ((data[0] << 8) | data[1]) << 16
        elif rt == 5:
            print("entry point: 0x%08X" % struct.unpack('>I', data)[0], file=sys.stderr)
    lo, hi = min(mem), max(mem)
    img = bytearray(hi - lo + 1)
    for a, v in mem.items():
        img[a - lo] = v
    return lo, bytes(img)

if __name__ == '__main__':
    lo, img = parse(sys.argv[1])
    open(sys.argv[2], 'wb').write(img)
    print("flash 0x%08X..0x%08X (%d bytes)" % (lo, lo + len(img) - 1, len(img)), file=sys.stderr)
    print("initial SP  : 0x%08X" % struct.unpack_from('<I', img, 0)[0], file=sys.stderr)
    print("reset vector: 0x%08X" % struct.unpack_from('<I', img, 4)[0], file=sys.stderr)
