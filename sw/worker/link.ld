/* Worker bare-metal programs: code and data from 0x8000_0000 (unit RAM). */
OUTPUT_ARCH("riscv")
ENTRY(_start)
SECTIONS
{
    . = 0x80000000;
    .text.init : { *(.text.init) }
    .text : { *(.text*) }
    . = 0x80010000;
    .ufetch : { *(.ufetch) }      /* code placed at a fixed address for fetch-PMP tests */
    . = ALIGN(0x1000);
    .tohost : { *(.tohost) }
    .data : { *(.data*) *(.sdata*) *(.rodata*) }
    .bss : { *(.bss*) *(.sbss*) *(COMMON) }
    _end = .;
}
