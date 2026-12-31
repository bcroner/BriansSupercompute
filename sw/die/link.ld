OUTPUT_ARCH("riscv")
ENTRY(_start)
SECTIONS
{
    . = 0x80000000;
    .text.init : { *(.text.init) }
    .text : { *(.text*) }
    .rodata : { *(.rodata*) *(.srodata*) }
    . = ALIGN(0x40);
    .tohost : { *(.tohost) }
    .data : { *(.data*) *(.sdata*) }
    .bss : { *(.bss*) *(.sbss*) *(COMMON) }
    . = ALIGN(16);
    _end = .;
    _stack_top = . + 0x24000;          /* up to 18 harts x 8 KB */
}
