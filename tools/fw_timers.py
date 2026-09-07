import struct, collections
from capstone import *
img=open('fw.bin','rb').read(); BASE=0x08000000
md=Cs(CS_ARCH_ARM, CS_MODE_THUMB|CS_MODE_MCLASS); md.detail=True
TIM={0x40010000:'TIM1',0x40010400:'TIM8',0x40000000:'TIM2',0x40000400:'TIM3',
0x40000800:'TIM4',0x40000C00:'TIM5',0x40001000:'TIM6',0x40001400:'TIM7',
0x40014000:'TIM9',0x40014400:'TIM10',0x40002000:'TIM14'}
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

print("=== every timer-base reference, with the register offset touched next ===")
REG={0x00:'CR1',0x04:'CR2',0x08:'SMCR',0x0C:'DIER',0x10:'SR',0x14:'EGR',0x18:'CCMR1',
     0x1C:'CCMR2',0x20:'CCER',0x24:'CNT',0x28:'PSC',0x2C:'ARR',0x30:'RCR',0x34:'CCR1'}
seen=collections.Counter()
for n,i in enumerate(ins):
    v=litof(i)
    if v not in TIM: continue
    ctx=[]
    for k in range(n+1,min(len(ins),n+6)):
        p=ins[k]
        if p.mnemonic in ('adds','add') and '#' in p.op_str:
            try: ctx.append(REG.get(int(p.op_str.split('#')[1],0),'+0x%X'%int(p.op_str.split('#')[1],0)))
            except: pass
        if p.mnemonic in ('str','strh','ldr','ldrh') and '#' in p.op_str:
            try: ctx.append(('W:' if p.mnemonic.startswith('str') else 'R:')+REG.get(int(p.op_str.split('#')[-1].strip(']'),0),'?'))
            except: pass
    seen[(TIM[v], tuple(ctx[:2]))]+=1
for (t,c),n in sorted(seen.items()):
    print("  %-6s %-24s x%d"%(t, ",".join(c) or "(call/other)", n))

print("\n=== SMCR (encoder-mode) writes anywhere? ===")
hits=[i for i in ins if i.mnemonic.startswith('str') and i.op_str.endswith('#8]')]
print("  str to +0x08 offsets:", len(hits), "(would include non-timer structs)")
print("\n=== ETH_MAC / ETH_DMA reference sites ===")
for n,i in enumerate(ins):
    v=litof(i)
    if v in (0x40028000,0x40029000):
        print("  %08X  %s -> %s"%(i.address,'ETH_MAC' if v==0x40028000 else 'ETH_DMA',
              " | ".join("%s %s"%(ins[k].mnemonic,ins[k].op_str) for k in range(n+1,min(len(ins),n+3)))[:70]))
