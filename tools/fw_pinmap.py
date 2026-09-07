import struct, collections
from capstone import *
img=open('fw.bin','rb').read(); BASE=0x08000000
md=Cs(CS_ARCH_ARM, CS_MODE_THUMB|CS_MODE_MCLASS); md.detail=True
PORT={0x40020000:'A',0x40020400:'B',0x40020800:'C',0x40020C00:'D',
      0x40021000:'E',0x40021400:'F',0x40021800:'G'}
H={0x08002850:'readOut',0x08002862:'CLR',0x08002866:'SET',0x0800283E:'readIn'}
ins=[]; o=0x188
while o < len(img)-1:
    got=False
    for i in md.disasm(img[o:], BASE+o):
        ins.append(i); o=i.address-BASE+i.size; got=True
    if not got: o+=2
def lit(a):
    x=(a & ~3)-BASE
    return struct.unpack_from('<I',img,x)[0] if 0<=x<len(img)-3 else None
def litof(i):
    if i.mnemonic.startswith('ldr') and 'pc' in i.op_str:
        j=i.op_str.rfind('#')
        if j>0:
            try: return lit((i.address+4)+int(i.op_str[j+1:].strip(']'),0))
            except: return None
def bits(m):
    return [b for b in range(16) if m>>b & 1]
use=collections.defaultdict(lambda: collections.Counter())
bulk=collections.defaultdict(lambda: collections.Counter())
for n,i in enumerate(ins):
    if i.mnemonic!='bl': continue
    try: t=int(i.op_str.strip('#'),0)
    except: continue
    if t not in H: continue
    port=pin=None
    for k in range(n-1,max(0,n-10),-1):
        p=ins[k]; v=litof(p)
        if port is None and v in PORT: port=PORT[v]
        if pin is None and p.mnemonic in ('movs','mov','mov.w') and p.op_str.startswith('r1,') and '#' in p.op_str:
            try: pin=int(p.op_str.split('#')[1],0)
            except: pass
        if port and pin: break
    if port and pin:
        nb=len(bits(pin))
        if nb==1:
            use[('P%s%d'%(port,bits(pin)[0]))][H[t]]+=1
        else:
            bulk[(port,pin)][H[t]]+=1
print("=== GPIO pin usage map (from call sites) ===")
print("  pin     SET  CLR  readOut  readIn   role")
def role(c):
    if c['readIn'] and not (c['SET'] or c['CLR']): return 'INPUT (sensor/limit)'
    if (c['SET'] or c['CLR']) and c['readOut']: return 'OUTPUT, read-back-toggled  <- STEP-like'
    if c['SET'] or c['CLR']: return 'OUTPUT (level: DIR / valve / enable)'
    return '?'
for k in sorted(use, key=lambda p:(p[1], int(p[2:]))):
    c=use[k]
    print("  %-6s  %3d  %3d  %5d  %6d   %s"%(k,c['SET'],c['CLR'],c['readOut'],c['readIn'],role(c)))
print("\ntotal distinct single-bit pins:", len(use))
print("\n=== multi-bit (bulk) writes — init / all-off, not per-pin control ===")
for (p,m),c in sorted(bulk.items()):
    print("  GPIO%s mask 0x%04X (%2d pins: %s)  SET=%d CLR=%d"%(p,m,len(bits(m)),",".join(str(b) for b in bits(m)),c['SET'],c['CLR']))
