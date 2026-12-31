# Start-up for the bare-metal host and die-controller programs: an 8 KB stack
# per hart below _stack_top, then main(hartid). The finisher ends the run.
    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    la    sp, _stack_top
    slli  t0, a0, 13
    sub   sp, sp, t0
    call  main
1:  wfi
    j     1b

    .section .tohost, "aw"
    .align 6
    .globl tohost
tohost: .dword 0
