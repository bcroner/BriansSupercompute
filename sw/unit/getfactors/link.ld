OUTPUT_ARCH("riscv")
ENTRY(_start)
SECTIONS
{
    . = 0x103FC0000;
    .text.init : { *(.text.init) }
    .text : { *(.text*) }
    .rodata : { *(.rodata*) }
    .data : { *(.data*) }
    .bss : { *(.bss*) *(COMMON) }
    _end = .;
}
