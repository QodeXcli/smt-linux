/* STM32F407ZET6 memory map.
 *   Flash : 512 KB @ 0x08000000  (the "E" density part)
 *   SRAM  : 128 KB @ 0x20000000  (SRAM1 112K + SRAM2 16K, contiguous)
 *   CCM   :  64 KB @ 0x10000000  (Core-Coupled Memory; not DMA-accessible)
 * Verify against your exact part marking before flashing. */
MEMORY
{
  FLASH  : ORIGIN = 0x08000000, LENGTH = 512K
  RAM    : ORIGIN = 0x20000000, LENGTH = 128K
  CCMRAM : ORIGIN = 0x10000000, LENGTH = 64K
}

/* Put the stack at the top of main SRAM (default). CCM can hold the control-loop
 * working set if RAM gets tight, via a linker section; left unused by default. */
_stack_start = ORIGIN(RAM) + LENGTH(RAM);
