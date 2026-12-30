    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    la    t0, _start
    ld    t1, 0x7F8(t0)          # base_hartid = NL + 1 (written by controller)
    sub   a0, a0, t1             # worker_idx = 0 .. (16*NL - 1)

    # Give each worker a 256-byte private stack at _start + 0x800 + 256 * worker_idx
    slli  t2, a0, 8
    li    t3, 0x800
    add   sp, t0, t3
    add   sp, sp, t2
    addi  sp, sp, 240

    # Call C kernel: u64 getfactors_worker_main(u64 worker_idx, u64 arena_base)
    mv    a1, t0
    call  getfactors_worker_main

    # Store 64-bit result at _start + 0x11000 + 8 * worker_idx
    csrr  a1, mhartid
    la    t0, _start
    ld    t1, 0x7F8(t0)
    sub   t1, a1, t1
    slli  t2, t1, 3
    li    t3, 0x11000
    add   t2, t0, t3
    add   t2, t2, t2
    sd    a0, 0(t2)

    # Ring lane doorbell: 0x0200C000 + 8 * (worker_idx & 15)
    andi  t1, t1, 15
    slli  t1, t1, 3
    li    t2, 0x0200C000
    add   t1, t1, t2
    sd    a1, 0(t1)

1:  wfi
    j     1b
