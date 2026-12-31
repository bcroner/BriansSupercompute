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
/* the worker image must stay inside ARENA_CODE_MAX (sat3_arena.h): the
   per-worker stacks start right after it */
ASSERT(_end - 0x103FC0000 <= 0x4000, "worker image larger than ARENA_CODE_MAX")
