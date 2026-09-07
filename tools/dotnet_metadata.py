import struct, sys, json
data = open(sys.argv[1],'rb').read()
def u16(o): return struct.unpack_from('<H',data,o)[0]
def u32(o): return struct.unpack_from('<I',data,o)[0]

# PE
pe = u32(0x3c)
assert data[pe:pe+4]==b'PE\0\0'
nsec = u16(pe+6); optsz = u16(pe+20); opt = pe+24
magic = u16(opt)
dd = opt + (112 if magic==0x20b else 96)   # data directory
clihdr_rva = u32(dd + 14*8)
sec = pe+24+optsz
secs=[]
for i in range(nsec):
    o=sec+i*40
    secs.append((u32(o+12), u32(o+8), u32(o+20), u32(o+16)))  # vaddr, vsize, praw, sraw
def rva2off(r):
    for va,vs,pr,sr in secs:
        if va<=r<va+max(vs,sr): return pr + (r-va)
    raise ValueError(hex(r))

cli = rva2off(clihdr_rva)
meta_rva = u32(cli+8); meta_sz = u32(cli+12)
m = rva2off(meta_rva)
assert data[m:m+4]==b'BSJB'
vlen = u32(m+12)
p = m+16+vlen
p += 4  # flags(2)+streams(2) -> actually flags u16 at p, streams u16 at p+2
nstreams = u16(p-2)
streams={}
for i in range(nstreams):
    off=u32(p); size=u32(p+4); p+=8
    e=data.index(b'\0',p); name=data[p:e].decode()
    p = e+1
    p = (p - m + 3)//4*4 + m
    streams[name]=(m+off, size)

so,ss = streams['#Strings']
strings_blob = data[so:so+ss]
def s_at(i):
    e = strings_blob.index(b'\0', i)
    return strings_blob[i:e].decode('utf-8','replace')

# #~ tables
to,ts = streams.get('#~', streams.get('#-'))
heapsizes = data[to+6]
valid = struct.unpack_from('<Q',data,to+8)[0]
sorted_ = struct.unpack_from('<Q',data,to+16)[0]
q = to+24
rows={}
for i in range(64):
    if valid>>i & 1:
        rows[i]=u32(q); q+=4

SIDX = 4 if heapsizes&1 else 2
GIDX = 4 if heapsizes&2 else 2
BIDX = 4 if heapsizes&4 else 2
def ridx(t): return 4 if rows.get(t,0)>=65536 else 2

# coded index sizes
CODED = {
 'TypeDefOrRef':([2,1,27],2),'HasConstant':([4,8,23],2),
 'HasCustomAttribute':([6,4,1,2,8,9,10,3,17,20,23,26,27,28,0,14,21,22,32,35,38,39,42,44],5),
 'HasFieldMarshal':([4,8],1),'HasDeclSecurity':([2,6,32],2),
 'MemberRefParent':([2,1,26,6,27],3),'HasSemantics':([20,23],1),
 'MethodDefOrRef':([6,10],1),'MemberForwarded':([4,6],1),
 'Implementation':([38,35,39],2),'CustomAttributeType':([0,0,6,10,0],3),
 'ResolutionScope':([0,26,35,2],2),'TypeOrMethodDef':([2,6],1)}
def cidx(name):
    tags,bits = CODED[name]
    mx = max(rows.get(t,0) for t in tags)
    return 4 if mx >= (1<<(16-bits)) else 2

# row sizes for tables we must skip, in table-id order
def rowsize(t):
    S,G,B,R,C = SIDX,GIDX,BIDX,ridx,cidx
    return {
     0:  2+S+S,                                  # Module: gen, name, mvid, encid, encbase -> fix below
    }.get(t)
# explicit definitions
def size_of(t):
    S,G,B = SIDX,GIDX,BIDX
    if t==0:  return 2+S+G+G+G                       # Module
    if t==1:  return cidx('ResolutionScope')+S+S     # TypeRef
    if t==2:  return 4+S+S+cidx('TypeDefOrRef')+ridx(4)+ridx(6)  # TypeDef
    if t==4:  return 2+S+B                           # Field
    if t==6:  return 4+2+2+S+B+ridx(8)               # MethodDef
    if t==8:  return 2+2+S                           # Param
    if t==9:  return ridx(2)+cidx('TypeDefOrRef')    # InterfaceImpl
    if t==10: return cidx('MemberRefParent')+S+B     # MemberRef
    if t==11: return 1+1+cidx('HasConstant')+B       # Constant
    if t==12: return cidx('HasCustomAttribute')+cidx('CustomAttributeType')+B
    if t==13: return cidx('HasFieldMarshal')+B
    if t==14: return 2+cidx('HasDeclSecurity')+B
    if t==15: return 2+4+ridx(2)
    if t==16: return 4+ridx(4)
    if t==17: return B
    if t==18: return 4+ridx(4)
    if t==19: return 4+ridx(2)
    if t==20: return 2+S+S+ridx(2)
    if t==21: return 2+cidx('HasSemantics')+B if False else 2+B+cidx('HasSemantics')
    if t==22: return S+B
    if t==23: return ridx(2)+S+B if False else 2+S+B
    if t==24: return 2+ridx(6)+cidx('HasSemantics')
    if t==25: return ridx(2)+cidx('MethodDefOrRef')+cidx('MethodDefOrRef')
    if t==26: return S
    if t==27: return B
    if t==28: return 2+2+S+cidx('MemberForwarded')+ridx(26)
    if t==29: return 4+ridx(4)
    if t==32: return 2+2+2+2+4+B+S+S+B
    if t==35: return B+S+S
    if t==38: return 4+4+S+S+B
    if t==39: return 4+4+S+S+cidx('Implementation')
    if t==40: return 4+4+S+cidx('Implementation')
    if t==41: return ridx(2)+ridx(2)
    if t==42: return 2+2+cidx('TypeOrMethodDef')+S
    if t==43: return cidx('TypeDefOrRef')+B
    if t==44: return 2+ridx(42)+cidx('TypeDefOrRef')
    raise ValueError(t)

# Find offset of Field(4) and TypeDef(2) tables
off = q
tbl_off={}
for t in sorted(rows):
    tbl_off[t]=off
    off += rows[t]*size_of(t)

def read_idx(o,sz): return u16(o) if sz==2 else u32(o)

# TypeDef
tds=[]
o=tbl_off[2]; rs=size_of(2)
for i in range(rows[2]):
    name = s_at(read_idx(o+4,SIDX)); ns = s_at(read_idx(o+4+SIDX,SIDX))
    flist = read_idx(o+4+SIDX+SIDX+cidx('TypeDefOrRef'), ridx(4))
    tds.append((ns,name,flist)); o+=rs

# Field
fields=[]
o=tbl_off[4]; rs=size_of(4)
for i in range(rows[4]):
    flags=u16(o); name=s_at(read_idx(o+2,SIDX))
    fields.append((flags,name)); o+=rs

out=[]
for i,(ns,name,flist) in enumerate(tds):
    end = tds[i+1][2] if i+1<len(tds) else len(fields)+1
    out.append({'type': (ns+'.' if ns else '')+name,
                'fields':[f[1] for f in fields[flist-1:end-1]]})
json.dump(out, open(sys.argv[2],'w'), ensure_ascii=False, indent=1)
print('typedefs',len(tds),'fields',len(fields))
