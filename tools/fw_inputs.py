import struct
from capstone import *
img=open('fw.bin','rb').read(); BASE=0x08000000
md=Cs(CS_ARCH_ARM, CS_MODE_THUMB|CS_MODE_MCLASS); md.detail=True
PORT={0x40020000:'GPIOA',0x40020400:'GPIOB',0x40020800:'GPIOC',0x40020C00:'GPIOD',
0x40021000:'GPIOE',0x40021400:'GPIOF',0x40021800:'GPIOG'}
READ_BIT=0x0800283E
def lit(a):
    o=(a & ~3)-BASE
    return struct.unpack_from('<I',img,o)[0] if 0<=o<len(img)-3 else None
# Linear sweep from the end of the vector table, resuming past embedded literal
# pools (capstone stops at the first undecodable halfword).
START=0x188
ins=[]; o=START
while o < len(img)-1:
    got=False
    for i in md.disasm(img[o:], BASE+o):
        ins.append(i); o=i.address-BASE+i.size; got=True
    if not got: o+=2
print("decoded %d instructions"%len(ins))
idx={i.address:n for n,i in enumerate(ins)}

def literal_of(i):
    if i.mnemonic.startswith('ldr') and 'pc' in i.op_str:
        j=i.op_str.rfind('#')
        if j>0:
            try: return lit((i.address+4)+int(i.op_str[j+1:].strip(']'),0))
            except: return None
    return None

print("=== every GPIO_ReadInputDataBit(port, pin) call site ===")
print("   addr        port    pin(mask)  test-after")
sites=[]
for n,i in enumerate(ins):
    if i.mnemonic=='bl' and i.op_str.strip('#')==hex(READ_BIT):
        port=pin=None
        for k in range(n-1,max(0,n-8),-1):
            p=ins[k]
            v=literal_of(p)
            if port is None and v in PORT: port=PORT[v]
            if pin is None and p.mnemonic in ('movs','mov','mov.w') and p.op_str.startswith('r1,'):
                try: pin=int(p.op_str.split('#')[1],0)
                except: pass
            if port and pin: break
        nxt=" ".join("%s %s"%(ins[k].mnemonic,ins[k].op_str) for k in range(n+1,min(len(ins),n+3)))
        sites.append((i.address,port,pin,nxt))
        print("  %08X  %-7s %-10s %s"%(i.address,port,('0x%X'%pin) if pin is not None else '?',nxt[:44]))

print("\n=== EXTI trigger-edge config (writes to RTSR 0x40013C08 / FTSR 0x40013C0C) ===")
for n,i in enumerate(ins):
    v=literal_of(i)
    if v in (0x40013C08,0x40013C0C,0x40013C00,0x40013C04):
        name={0x40013C00:'IMR',0x40013C04:'EMR',0x40013C08:'RTSR',0x40013C0C:'FTSR'}[v]
        ctx=" | ".join("%s %s"%(ins[k].mnemonic,ins[k].op_str) for k in range(n,min(len(ins),n+5)))
        print("  %08X  %-5s  %s"%(i.address,name,ctx[:110]))
