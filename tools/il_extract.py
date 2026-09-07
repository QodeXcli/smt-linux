#!/usr/bin/env python3
"""Self-contained .NET IL extractor for DSznkj12T.exe (no external deps).

Reuses the CLR metadata table-size logic from dotnet_metadata.py, then adds:
  - MethodDef RVAs + names, MemberRef/TypeRef name resolution, #US user strings
  - method-body (tiny/fat) parsing + IL disassembly of the opcode subset that
    byte-packing / scaling code actually uses
  - by-behaviour discovery of transport methods (bodies that call UdpClient/Socket
    Send/Receive) so the obfuscated method names don't matter

Usage: python3 tools/il_extract.py legacy/workspace_smt/DSznkj12T.exe
"""
import struct, sys

data = open(sys.argv[1], 'rb').read()
def u8(o):  return data[o]
def u16(o): return struct.unpack_from('<H', data, o)[0]
def u32(o): return struct.unpack_from('<I', data, o)[0]
def i8(o):  return struct.unpack_from('<b', data, o)[0]
def i32(o): return struct.unpack_from('<i', data, o)[0]
def f32(o): return struct.unpack_from('<f', data, o)[0]
def f64(o): return struct.unpack_from('<d', data, o)[0]

# ---- PE / CLI header ----
pe = u32(0x3c)
assert data[pe:pe+4] == b'PE\0\0'
nsec = u16(pe+6); optsz = u16(pe+20); opt = pe+24
magic = u16(opt)
dd = opt + (112 if magic == 0x20b else 96)
clihdr_rva = u32(dd + 14*8)
sec = pe+24+optsz
secs = []
for i in range(nsec):
    o = sec+i*40
    secs.append((u32(o+12), u32(o+8), u32(o+20), u32(o+16)))  # vaddr, vsize, praw, sraw
def rva2off(r):
    for va, vs, pr, sr in secs:
        if va <= r < va+max(vs, sr):
            return pr + (r-va)
    raise ValueError(hex(r))

cli = rva2off(clihdr_rva)
meta_rva = u32(cli+8)
m = rva2off(meta_rva)
assert data[m:m+4] == b'BSJB'
vlen = u32(m+12)
p = m+16+vlen
nstreams = u16(p+2)
p += 4
streams = {}
for i in range(nstreams):
    off = u32(p); size = u32(p+4); p += 8
    e = data.index(b'\0', p); name = data[p:e].decode()
    p = e+1
    p = (p - m + 3)//4*4 + m
    streams[name] = (m+off, size)

so, ss = streams['#Strings']; strings_blob = data[so:so+ss]
def s_at(i):
    e = strings_blob.index(b'\0', i); return strings_blob[i:e].decode('utf-8', 'replace')
uso, uss = streams.get('#US', (0, 0))
def us_at(i):
    # user-string heap: compressed length prefix, then UTF-16, trailing terminator byte
    o = uso+i
    b0 = data[o]
    if b0 & 0x80 == 0:
        ln = b0; o += 1
    elif b0 & 0xC0 == 0x80:
        ln = ((b0 & 0x3f) << 8) | data[o+1]; o += 2
    else:
        ln = ((b0 & 0x1f) << 24) | (data[o+1] << 16) | (data[o+2] << 8) | data[o+3]; o += 4
    return data[o:o+ln-1].decode('utf-16-le', 'replace') if ln else ''
bo, bs = streams['#Blob']
def blob_at(i):
    o = bo+i; b0 = data[o]
    if b0 & 0x80 == 0:
        ln = b0; o += 1
    elif b0 & 0xC0 == 0x80:
        ln = ((b0 & 0x3f) << 8) | data[o+1]; o += 2
    else:
        ln = ((b0 & 0x1f) << 24) | (data[o+1] << 16) | (data[o+2] << 8) | data[o+3]; o += 4
    return data[o:o+ln]

# ---- #~ tables ----
to, ts = streams.get('#~', streams.get('#-'))
heapsizes = data[to+6]
valid = struct.unpack_from('<Q', data, to+8)[0]
q = to+24
rows = {}
for i in range(64):
    if valid >> i & 1:
        rows[i] = u32(q); q += 4
SIDX = 4 if heapsizes & 1 else 2
GIDX = 4 if heapsizes & 2 else 2
BIDX = 4 if heapsizes & 4 else 2
def ridx(t): return 4 if rows.get(t, 0) >= 65536 else 2
CODED = {
 'TypeDefOrRef': ([2,1,27],2), 'HasConstant': ([4,8,23],2),
 'HasCustomAttribute': ([6,4,1,2,8,9,10,3,17,20,23,26,27,28,0,14,21,22,32,35,38,39,42,44],5),
 'HasFieldMarshal': ([4,8],1), 'HasDeclSecurity': ([2,6,32],2),
 'MemberRefParent': ([2,1,26,6,27],3), 'HasSemantics': ([20,23],1),
 'MethodDefOrRef': ([6,10],1), 'MemberForwarded': ([4,6],1),
 'Implementation': ([38,35,39],2), 'CustomAttributeType': ([0,0,6,10,0],3),
 'ResolutionScope': ([0,26,35,2],2), 'TypeOrMethodDef': ([2,6],1)}
def cidx(name):
    tags, bits = CODED[name]; mx = max(rows.get(t, 0) for t in tags)
    return 4 if mx >= (1 << (16-bits)) else 2
def size_of(t):
    S, G, B = SIDX, GIDX, BIDX
    if t == 0:  return 2+S+G+G+G
    if t == 1:  return cidx('ResolutionScope')+S+S
    if t == 2:  return 4+S+S+cidx('TypeDefOrRef')+ridx(4)+ridx(6)
    if t == 4:  return 2+S+B
    if t == 6:  return 4+2+2+S+B+ridx(8)
    if t == 8:  return 2+2+S
    if t == 9:  return ridx(2)+cidx('TypeDefOrRef')
    if t == 10: return cidx('MemberRefParent')+S+B
    if t == 11: return 1+1+cidx('HasConstant')+B
    if t == 12: return cidx('HasCustomAttribute')+cidx('CustomAttributeType')+B
    if t == 13: return cidx('HasFieldMarshal')+B
    if t == 14: return 2+cidx('HasDeclSecurity')+B
    if t == 15: return 2+4+ridx(2)
    if t == 16: return 4+ridx(4)
    if t == 17: return B
    if t == 18: return 4+ridx(4)
    if t == 19: return 4+ridx(2)
    if t == 20: return 2+S+S+ridx(2)
    if t == 21: return 2+B+cidx('HasSemantics')
    if t == 22: return S+B
    if t == 23: return 2+S+B
    if t == 24: return 2+ridx(6)+cidx('HasSemantics')
    if t == 25: return ridx(2)+cidx('MethodDefOrRef')+cidx('MethodDefOrRef')
    if t == 26: return S
    if t == 27: return B
    if t == 28: return 2+2+S+cidx('MemberForwarded')+ridx(26)
    if t == 29: return 4+ridx(4)
    if t == 32: return 2+2+2+2+4+B+S+S+B
    if t == 35: return B+S+S
    if t == 38: return 4+4+S+S+B
    if t == 39: return 4+4+S+S+cidx('Implementation')
    if t == 40: return 4+4+S+cidx('Implementation')
    if t == 41: return ridx(2)+ridx(2)
    if t == 42: return 2+2+cidx('TypeOrMethodDef')+S
    if t == 43: return cidx('TypeDefOrRef')+B
    if t == 44: return 2+ridx(42)+cidx('TypeDefOrRef')
    raise ValueError(t)
off = q; tbl_off = {}
for t in sorted(rows):
    tbl_off[t] = off; off += rows[t]*size_of(t)
def read_idx(o, sz): return u16(o) if sz == 2 else u32(o)

# ---- TypeRef ----
typeref = {}   # rid -> (ns, name)
o = tbl_off.get(1); rs = size_of(1)
for i in range(rows.get(1, 0)):
    rscope = cidx('ResolutionScope')
    name = s_at(read_idx(o+rscope, SIDX)); ns = s_at(read_idx(o+rscope+SIDX, SIDX))
    typeref[i+1] = (ns, name); o += rs

# ---- TypeDef (for owner lookup of methods) ----
typedef = []   # (ns, name, methodlist_start)
o = tbl_off[2]; rs = size_of(2)
mlist_col = 4+SIDX+SIDX+cidx('TypeDefOrRef')+ridx(4)
for i in range(rows[2]):
    ns = s_at(read_idx(o+4, SIDX)); name = s_at(read_idx(o+4+SIDX, SIDX))
    mstart = read_idx(o+mlist_col, ridx(6))
    typedef.append((ns, name, mstart)); o += rs

# ---- MemberRef ----
memberref = {}  # rid -> "Owner::name"
o = tbl_off.get(10); rs = size_of(10)
mrp = cidx('MemberRefParent')
for i in range(rows.get(10, 0)):
    par = read_idx(o, mrp)
    tag = par & 0x7; idx = par >> 3
    owner = '?'
    if tag == 1 and idx in typeref:  # TypeRef
        ns, nm = typeref[idx]; owner = (ns+'.' if ns else '')+nm
    elif tag == 0:  # TypeDef
        if 1 <= idx <= len(typedef):
            ns, nm = typedef[idx-1][:2]; owner = (ns+'.' if ns else '')+nm
    name = s_at(read_idx(o+mrp, SIDX))
    memberref[i+1] = owner+'::'+name; o += rs

# ---- MethodDef ----
methods = []   # (rid, rva, name, sigblob)
o = tbl_off[6]; rs = size_of(6)
for i in range(rows[6]):
    rva = u32(o); name = s_at(read_idx(o+8, SIDX)); sig = read_idx(o+8+SIDX, BIDX)
    methods.append((i+1, rva, name, sig)); o += rs
# owner type for each method rid
owner_of = {}
for ti, (ns, nm, mstart) in enumerate(typedef):
    mend = typedef[ti+1][2] if ti+1 < len(typedef) else len(methods)+1
    for rid in range(mstart, mend):
        owner_of[rid] = (ns+'.' if ns else '')+nm

def tok_name(tok):
    tbl = tok >> 24; rid = tok & 0xFFFFFF
    if tbl == 0x0A: return memberref.get(rid, 'memberref#%d' % rid)
    if tbl == 0x06:
        for r, rva, nm, sig in methods:
            if r == rid: return (owner_of.get(rid, '?')+'::'+nm)
        return 'method#%d' % rid
    if tbl == 0x01:
        ns, nm = typeref.get(rid, ('', '?')); return (ns+'.' if ns else '')+nm
    if tbl == 0x1B: return 'typespec#%d' % rid
    if tbl == 0x2B: return 'methodspec#%d' % rid
    return 'tok:%08x' % tok

# ---- IL opcode table (subset, with operand widths) ----
# width codes: 0 none, 1 int8, 2 int16(var), 4 int32/token/float32, 8 int64/float64, 'S' switch
OPS = {
 0x00:('nop',0),0x01:('break',0),0x02:('ldarg.0',0),0x03:('ldarg.1',0),0x04:('ldarg.2',0),
 0x05:('ldarg.3',0),0x06:('ldloc.0',0),0x07:('ldloc.1',0),0x08:('ldloc.2',0),0x09:('ldloc.3',0),
 0x0a:('stloc.0',0),0x0b:('stloc.1',0),0x0c:('stloc.2',0),0x0d:('stloc.3',0),
 0x0e:('ldarg.s',1),0x0f:('ldarga.s',1),0x10:('starg.s',1),0x11:('ldloc.s',1),
 0x12:('ldloca.s',1),0x13:('stloc.s',1),0x14:('ldnull',0),0x15:('ldc.i4.m1',0),
 0x16:('ldc.i4.0',0),0x17:('ldc.i4.1',0),0x18:('ldc.i4.2',0),0x19:('ldc.i4.3',0),
 0x1a:('ldc.i4.4',0),0x1b:('ldc.i4.5',0),0x1c:('ldc.i4.6',0),0x1d:('ldc.i4.7',0),
 0x1e:('ldc.i4.8',0),0x1f:('ldc.i4.s',1),0x20:('ldc.i4',4),0x21:('ldc.i8',8),
 0x22:('ldc.r4','f4'),0x23:('ldc.r8','f8'),0x25:('dup',0),0x26:('pop',0),
 0x27:('jmp',4),0x28:('call',4),0x29:('calli',4),0x2a:('ret',0),
 0x2b:('br.s',1),0x2c:('brfalse.s',1),0x2d:('brtrue.s',1),0x2e:('beq.s',1),0x2f:('bge.s',1),
 0x30:('bgt.s',1),0x31:('ble.s',1),0x32:('blt.s',1),0x33:('bne.un.s',1),0x34:('bge.un.s',1),
 0x35:('bgt.un.s',1),0x36:('ble.un.s',1),0x37:('blt.un.s',1),0x38:('br',4),0x39:('brfalse',4),
 0x3a:('brtrue',4),0x3b:('beq',4),0x3c:('bge',4),0x3d:('bgt',4),0x3e:('ble',4),0x3f:('blt',4),
 0x40:('bne.un',4),0x45:('switch','S'),
 0x46:('ldind.i1',0),0x47:('ldind.u1',0),0x48:('ldind.i2',0),0x49:('ldind.u2',0),
 0x4a:('ldind.i4',0),0x4b:('ldind.u4',0),0x4c:('ldind.i8',0),0x4d:('ldind.i',0),
 0x4e:('ldind.r4',0),0x4f:('ldind.r8',0),0x50:('ldind.ref',0),0x51:('stind.ref',0),
 0x52:('stind.i1',0),0x53:('stind.i2',0),0x54:('stind.i4',0),0x55:('stind.i8',0),
 0x56:('stind.r4',0),0x57:('stind.r8',0),0x58:('add',0),0x59:('sub',0),0x5a:('mul',0),
 0x5b:('div',0),0x5c:('div.un',0),0x5d:('rem',0),0x5f:('and',0),0x60:('or',0),0x61:('xor',0),
 0x62:('shl',0),0x63:('shr',0),0x64:('shr.un',0),0x65:('neg',0),0x66:('not',0),
 0x67:('conv.i1',0),0x68:('conv.i2',0),0x69:('conv.i4',0),0x6a:('conv.i8',0),0x6b:('conv.r4',0),
 0x6c:('conv.r8',0),0x6d:('conv.u4',0),0x6e:('conv.u8',0),0x6f:('callvirt',4),
 0x70:('cpobj',4),0x71:('ldobj',4),0x72:('ldstr',4),0x73:('newobj',4),0x74:('castclass',4),
 0x75:('isinst',4),0x76:('conv.r.un',0),0x79:('unbox',4),0x7a:('throw',0),
 0x7b:('ldfld',4),0x7c:('ldflda',4),0x7d:('stfld',4),0x7e:('ldsfld',4),0x7f:('ldsflda',4),
 0x80:('stsfld',4),0x81:('stobj',4),0x82:('conv.ovf.i1.un',0),0x8c:('box',4),0x8d:('newarr',4),
 0x8e:('ldlen',0),0x8f:('ldelema',4),0x90:('ldelem.i1',0),0x91:('ldelem.u1',0),
 0x92:('ldelem.i2',0),0x93:('ldelem.u2',0),0x94:('ldelem.i4',0),0x95:('ldelem.u4',0),
 0x96:('ldelem.i8',0),0x97:('ldelem.i',0),0x98:('ldelem.r4',0),0x99:('ldelem.r8',0),
 0x9a:('ldelem.ref',0),0x9b:('stelem.i',0),0x9c:('stelem.i1',0),0x9d:('stelem.i2',0),
 0x9e:('stelem.i4',0),0x9f:('stelem.i8',0),0xa0:('stelem.r4',0),0xa1:('stelem.r8',0),
 0xa2:('stelem.ref',0),0xa3:('ldelem',4),0xa4:('stelem',4),0xa5:('unbox.any',4),
 0xc6:('ceq(pre?)',0),0xd0:('ldtoken',4),0xd1:('conv.u2',0),0xd2:('conv.u1',0),0xd3:('conv.i',0),
 0xdd:('leave',4),0xde:('leave.s',1),0xdf:('stind.i',0),0xe0:('conv.u',0),
}
OPS2 = {  # 0xFE prefix
 0x01:('ceq',0),0x02:('cgt',0),0x03:('cgt.un',0),0x04:('clt',0),0x05:('clt.un',0),
 0x06:('ldftn',4),0x07:('ldvirtftn',4),0x09:('ldarg',2),0x0a:('ldarga',2),0x0b:('starg',2),
 0x0c:('ldloc',2),0x0d:('ldloca',2),0x0e:('stloc',2),0x0f:('localloc',0),0x11:('endfilter',0),
 0x12:('unaligned.',1),0x13:('volatile.',0),0x14:('tail.',0),0x15:('initobj',4),
 0x16:('constrained.',4),0x17:('cpblk',0),0x18:('initblk',0),0x1a:('rethrow',0),
 0x1c:('sizeof',4),0x1d:('refanytype',0),0x1e:('readonly.',0),
}

def disasm(il):
    out = []; i = 0; n = len(il)
    while i < n:
        pc = i; b = il[i]; i += 1
        if b == 0xfe:
            b2 = il[i]; i += 1; nm, w = OPS2.get(b2, ('fe%02x' % b2, 0))
        else:
            nm, w = OPS.get(b, ('op%02x' % b, 0))
        arg = ''
        if w == 0:
            pass
        elif w == 1:
            arg = str(i8(bodyoff+i)) if nm.endswith('.s') or 'arg' in nm or 'loc' in nm else str(il[i]); i += 1
        elif w == 2:
            arg = str(struct.unpack_from('<h', il, i)[0]); i += 2
        elif w == 4:
            v = struct.unpack_from('<i', il, i)[0]; i += 4
            if nm in ('call', 'callvirt', 'newobj', 'ldftn', 'ldvirtftn', 'jmp'):
                arg = tok_name(v & 0xFFFFFFFF)
            elif nm == 'ldstr':
                arg = '"%s"' % us_at(v & 0xFFFFFF)
            elif nm in ('ldfld', 'stfld', 'ldsfld', 'stsfld', 'ldflda'):
                arg = tok_name(v & 0xFFFFFFFF)
            elif nm in ('newarr', 'box', 'castclass', 'isinst', 'ldtoken', 'initobj', 'ldelem', 'stelem', 'unbox.any', 'ldelema'):
                arg = tok_name(v & 0xFFFFFFFF)
            elif nm == 'ldc.i4':
                arg = str(v)
            else:
                arg = str(v)
        elif w == 'f4':
            arg = repr(struct.unpack_from('<f', il, i)[0]); i += 4
        elif w == 'f8':
            arg = repr(struct.unpack_from('<d', il, i)[0]); i += 8
        elif w == 'S':
            cnt = struct.unpack_from('<I', il, i)[0]; i += 4 + 4*cnt; arg = 'switch[%d]' % cnt
        out.append((pc, nm, arg))
    return out

# body offset global used by disasm for signed reads (we pass il as bytes; use il directly)
bodyoff = 0
def get_body(rva):
    o = rva2off(rva); b0 = data[o]
    if (b0 & 3) == 2:
        size = b0 >> 2; return data[o+1:o+1+size]
    elif (b0 & 3) == 3:
        codesize = u32(o+4); return data[o+12:o+12+codesize]
    return b''

# fix disasm's signed int8 read: operate on the il slice directly
def disasm2(il):
    out = []; i = 0; n = len(il)
    while i < n:
        pc = i; b = il[i]; i += 1
        if b == 0xfe:
            b2 = il[i]; i += 1; nm, w = OPS2.get(b2, ('fe%02x' % b2, 0))
        else:
            nm, w = OPS.get(b, ('op%02x' % b, 0))
        arg = ''
        if w == 0:
            pass
        elif w == 1:
            arg = str(struct.unpack_from('<b', il, i)[0]); i += 1
        elif w == 2:
            arg = str(struct.unpack_from('<h', il, i)[0]); i += 2
        elif w == 4:
            v = struct.unpack_from('<I', il, i)[0]; i += 4
            if nm in ('call', 'callvirt', 'newobj', 'ldftn', 'ldvirtftn', 'jmp',
                      'ldfld', 'stfld', 'ldsfld', 'stsfld', 'ldflda',
                      'newarr', 'box', 'castclass', 'isinst', 'ldtoken', 'initobj',
                      'ldelem', 'stelem', 'unbox.any', 'ldelema', 'sizeof', 'constrained.'):
                arg = tok_name(v)
            elif nm == 'ldstr':
                arg = '"%s"' % us_at(v & 0xFFFFFF)
            else:
                arg = str(struct.unpack_from('<i', il, i-4)[0])
        elif w == 'f4':
            arg = repr(struct.unpack_from('<f', il, i)[0]); i += 4
        elif w == 'f8':
            arg = repr(struct.unpack_from('<d', il, i)[0]); i += 8
        elif w == 'S':
            cnt = struct.unpack_from('<I', il, i)[0]; i += 4 + 4*cnt; arg = 'switch[%d]' % cnt
        out.append((pc, nm, arg))
    return out

NET_HINTS = ('UdpClient', 'Socket', 'IPEndPoint', 'IPAddress', '.Send', '::Send',
             '::Receive', 'BeginSend', 'SendTo', 'ReceiveFrom')
def is_transport(ops):
    for pc, nm, arg in ops:
        if nm in ('call', 'callvirt', 'newobj') and any(h in arg for h in NET_HINTS):
            return True
    return False

# ---- scan all methods ----
transport = []
for rid, rva, name, sig in methods:
    if rva == 0:
        continue
    il = get_body(rva)
    if not il:
        continue
    ops = disasm2(il)
    if is_transport(ops):
        transport.append((rid, name, owner_of.get(rid, '?'), ops))

print("=== %d method(s) touch UDP/Socket/IPEndPoint ===\n" % len(transport))
for rid, name, owner, ops in transport:
    consts = [a for pc, nm, a in ops if nm in ('ldc.r8', 'ldc.r4', 'ldc.i8') or (nm == 'ldc.i4' and a not in ('0', '1'))]
    strs = [a for pc, nm, a in ops if nm == 'ldstr']
    calls = [a for pc, nm, a in ops if nm in ('call', 'callvirt', 'newobj')]
    print("### method rid=%d  name=%r  owner=%s  (%d IL ops)" % (rid, name, owner, len(ops)))
    if strs:   print("   strings :", strs)
    if consts: print("   consts  :", consts[:40])
    net = [c for c in calls if any(h in c for h in NET_HINTS)]
    print("   net API :", net)
    print()
