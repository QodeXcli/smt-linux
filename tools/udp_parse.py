#!/usr/bin/env python3
"""Decode the SMT controller UDP protocol from a capture. Pure Python: reads both
pcapng and classic pcap, no scapy / tshark / libpcap needed.

What it does
------------
- extracts every UDP datagram, both directions
- prints, per datagram: timestamp, src:port -> dst:port, len, ASCII payload, hex
- tags PC->controller command datagrams (dst port 1000 / 2000, per docs/udp-protocol.md)
- optional: given ground-truth jog distances, pulls the integer out of the ASCII
  command and reports the 10/20/100 ratio + implied steps_per_mm

Usage
-----
    python3 tools/udp_parse.py capture.pcapng
    python3 tools/udp_parse.py capture.pcapng --host 192.168.1.116
    python3 tools/udp_parse.py capture.pcapng --ports 1000,2000 --only-cmd
    # scale check: give the mm distance you jogged for this single-axis file
    python3 tools/udp_parse.py 02_x_p10.pcapng --scale 10

No assumption is hard-coded about the command grammar — the whole point is to SHOW
you the ASCII so the grammar reads straight off the wire.
"""
import struct, sys, argparse, re

# ---------------- pcap / pcapng readers ----------------

def read_classic_pcap(data):
    """Yield (ts_float, linktype, frame_bytes) from a classic .pcap."""
    magic = data[:4]
    if magic in (b'\xd4\xc3\xb2\xa1', b'\xa1\xb2\xc3\xd4'):
        le = magic == b'\xd4\xc3\xb2\xa1'
        nano = False
    elif magic in (b'\x4d\x3c\xb2\xa1', b'\xa1\xb2\x3c\x4d'):
        le = magic == b'\x4d\x3c\xb2\xa1'
        nano = True
    else:
        return
    e = '<' if le else '>'
    linktype = struct.unpack_from(e+'I', data, 20)[0]
    o = 24
    n = len(data)
    while o + 16 <= n:
        ts_s, ts_frac, caplen, origlen = struct.unpack_from(e+'IIII', data, o)
        o += 16
        if o + caplen > n:
            break
        frame = data[o:o+caplen]
        o += caplen
        ts = ts_s + ts_frac / (1e9 if nano else 1e6)
        yield ts, linktype, frame

def read_pcapng(data):
    """Yield (ts_float, linktype, frame_bytes) from a .pcapng."""
    if data[:4] != b'\x0a\x0d\x0d\x0a':
        return
    # byte order from the first SHB
    bom = struct.unpack_from('<I', data, 8)[0]
    e = '<' if bom == 0x1A2B3C4D else '>'
    o = 0
    n = len(data)
    if_linktypes = []       # per interface
    if_tsresol = []         # per interface, ticks per second
    while o + 12 <= n:
        btype, blen = struct.unpack_from(e+'II', data, o)
        if blen < 12 or o + blen > n:
            break
        body = data[o+8:o+blen-4]
        if btype == 0x00000001:  # Interface Description Block
            linktype = struct.unpack_from(e+'H', body, 0)[0]
            tsresol = 1_000_000  # default 10^-6
            # parse options for if_tsresol (code 9)
            oo = 8
            while oo + 4 <= len(body):
                oc, ol = struct.unpack_from(e+'HH', body, oo)
                oo += 4
                if oc == 0:
                    break
                val = body[oo:oo+ol]
                if oc == 9 and ol >= 1:
                    r = val[0]
                    tsresol = (1 << (r & 0x7f)) if (r & 0x80) else (10 ** (r & 0x7f))
                oo += ol + ((4 - ol % 4) % 4)
            if_linktypes.append(linktype)
            if_tsresol.append(tsresol)
        elif btype == 0x00000006:  # Enhanced Packet Block
            ifid, tsh, tsl, caplen, origlen = struct.unpack_from(e+'IIIII', body, 0)
            frame = body[20:20+caplen]
            ticks = (tsh << 32) | tsl
            res = if_tsresol[ifid] if ifid < len(if_tsresol) else 1_000_000
            ts = ticks / res
            lt = if_linktypes[ifid] if ifid < len(if_linktypes) else 1
            yield ts, lt, frame
        elif btype == 0x00000003:  # Simple Packet Block
            origlen = struct.unpack_from(e+'I', body, 0)[0]
            frame = body[4:4+origlen]
            lt = if_linktypes[0] if if_linktypes else 1
            yield 0.0, lt, frame
        o += blen

# ---------------- L2/L3/L4 dissection ----------------

def parse_frame(linktype, frame):
    """Return (src_ip, src_port, dst_ip, dst_port, udp_payload) or None."""
    off = None
    if linktype == 1:            # Ethernet
        if len(frame) < 14:
            return None
        eth = struct.unpack_from('>H', frame, 12)[0]
        p = 14
        while eth == 0x8100 and len(frame) >= p + 4:   # VLAN tags
            eth = struct.unpack_from('>H', frame, p+2)[0]
            p += 4
        if eth != 0x0800:
            return None
        off = p
    elif linktype == 101:        # raw IP
        off = 0
    elif linktype in (0, 12, 14):  # loopback/null (BSD) or raw
        # DLT_NULL: 4-byte family header; try to skip if it looks like AF_INET
        if linktype == 0 and len(frame) >= 4:
            off = 4
        else:
            off = 0
    else:
        # unknown link type: try Ethernet as best effort
        off = 14
    if off is None or len(frame) < off + 20:
        return None
    ver_ihl = frame[off]
    if ver_ihl >> 4 != 4:
        return None
    ihl = (ver_ihl & 0xf) * 4
    proto = frame[off+9]
    if proto != 17:              # UDP
        return None
    src_ip = '.'.join(str(b) for b in frame[off+12:off+16])
    dst_ip = '.'.join(str(b) for b in frame[off+16:off+20])
    u = off + ihl
    if len(frame) < u + 8:
        return None
    sport, dport, ulen = struct.unpack_from('>HHH', frame, u)
    payload = frame[u+8:u+max(8, ulen)]
    return src_ip, sport, dst_ip, dport, payload

def ascii_repr(b):
    return ''.join(chr(c) if 32 <= c < 127 else '.' for c in b)

# ---------------- main ----------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('capture')
    ap.add_argument('--host', help='only datagrams to/from this IP (e.g. 192.168.1.116)')
    ap.add_argument('--ports', default='1000,2000', help='command dst ports to tag (default 1000,2000)')
    ap.add_argument('--only-cmd', action='store_true', help='only show tagged command datagrams')
    ap.add_argument('--scale', type=float, help='ground-truth mm jogged in this file; report steps_per_mm')
    args = ap.parse_args()

    data = open(args.capture, 'rb').read()
    if data[:4] == b'\x0a\x0d\x0d\x0a':
        recs = read_pcapng(data)
    else:
        recs = read_classic_pcap(data)

    cmd_ports = set(int(x) for x in args.ports.split(',') if x.strip())
    t0 = None
    shown = 0
    cmd_integers = []   # (dst_port, int_value, ascii) for --scale
    for ts, lt, frame in recs:
        d = parse_frame(lt, frame)
        if not d:
            continue
        sip, sport, dip, dport, payload = d
        if args.host and args.host not in (sip, dip):
            continue
        is_cmd = dport in cmd_ports
        if args.only_cmd and not is_cmd:
            continue
        if t0 is None:
            t0 = ts
        rel = ts - t0 if ts else 0.0
        tag = '  <CMD:%d>' % dport if is_cmd else ''
        txt = ascii_repr(payload)
        print('[%+9.4fs] %15s:%-5d -> %15s:%-5d  len=%-4d%s  |%s|'
              % (rel, sip, sport, dip, dport, len(payload), tag, txt))
        if len(payload) <= 64:
            print('             hex: %s' % payload.hex(' '))
        shown += 1
        if is_cmd and args.scale:
            for mm in re.findall(r'-?\d+', txt):
                cmd_integers.append((dport, int(mm), txt))

    print('\n%d datagram(s) shown.' % shown)

    if args.scale and cmd_integers:
        print('\n--- scale check (ground truth = %.3f mm) ---' % args.scale)
        # the coordinate is usually the largest-magnitude integer in the command
        best = max(cmd_integers, key=lambda t: abs(t[1]))
        port, val, txt = best
        print('command on port %d: %r' % (port, txt))
        print('largest integer field: %d' % val)
        if args.scale:
            print('implied steps_per_mm = %d / %.3f = %.4f' % (val, args.scale, val / args.scale))
        print('(cross-check against the 20 mm and 100 mm files: values should be ~2x and ~10x)')

if __name__ == '__main__':
    main()
