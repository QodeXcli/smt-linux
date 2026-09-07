import struct, sys
from capstone import *
from capstone.arm import *
img=open('fw.bin','rb').read(); BASE=0x08000000
md=Cs(CS_ARCH_ARM, CS_MODE_THUMB|CS_MODE_MCLASS); md.detail=True
PERI={0x40020000:'GPIOA',0x40020400:'GPIOB',0x40020800:'GPIOC',0x40020C00:'GPIOD',
0x40021000:'GPIOE',0x40021400:'GPIOF',0x40021800:'GPIOG',0x40010000:'TIM1',0x40010400:'TIM8',
0x40000000:'TIM2',0x40000400:'TIM3',0x40000800:'TIM4',0x40000C00:'TIM5',0x40001000:'TIM6',
0x40001400:'TIM7',0x40014000:'TIM9',0x40014400:'TIM10',0x40002000:'TIM14',
0x40013C00:'EXTI',0x40023800:'RCC',0x40028000:'ETH_MAC',0x40029000:'ETH_DMA',
0x40011000:'USART1',0x40011400:'USART6',0x40012000:'ADC1'}
def lit(addr):
    o=(addr & ~3)-BASE
    return struct.unpack_from('<I',img,o)[0] if 0<=o<len(img)-3 else None
def dis(start, n=90, stop_on_pop=True):
    off=start-BASE
    out=[]
    for i in md.disasm(img[off:off+n*4], start):
        line="  %08X  %-8s %s"%(i.address, i.mnemonic, i.op_str)
        if 'pc' in i.op_str and i.mnemonic.startswith('ldr'):
            j=i.op_str.rfind('#')
            if j>0:
                try:
                    imm=int(i.op_str[j+1:].strip(']'),0)
                    v=lit((i.address+4)+imm)
                    if v is not None:
                        tag=PERI.get(v & ~0x3FF if (v&0xFFFF0000)==0x40000000 else v)
                        tag=PERI.get(v, tag)
                        ip = "%d.%d.%d.%d"%((v)&0xFF,(v>>8)&0xFF,(v>>16)&0xFF,(v>>24)&0xFF)
                        extra="=0x%08X"%v
                        if tag: extra+=" <%s>"%tag
                        elif (v&0xFF)==192 and (v>>8&0xFF)==168: extra+=" <IP %s>"%ip
                        line+="   ; %s"%extra
                except: pass
        out.append(line)
        if stop_on_pop and i.mnemonic in ('pop','bx') and ('pc' in i.op_str or i.op_str=='lr'):
            break
    return out
if __name__=='__main__':
    for a in sys.argv[1:]:
        addr=int(a,16) & ~1; print("### 0x%08X"%addr)
        print("\n".join(dis(addr)))
        print()
