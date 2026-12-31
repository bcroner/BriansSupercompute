    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    la    t0, _start
    ld    t1, 0x7F8(t0)          # base_hartid = NL + 1
    sub   a0, a0, t1             # local_worker_idx = 0 .. (16*NL - 1)

    # Give each worker a 256-byte private stack at _start + 0x800 + 256 * local_worker_idx
    slli  t2, a0, 8
    li    t3, 0x800
    add   sp, t0, t3
    add   sp, sp, t2
    addi  sp, sp, 240

    # Add unit's global worker offset stored at _start + 0x7F0
    ld    t4, 0x7F0(t0)
    add   a0, a0, t4             # global_worker_idx = unit_id * (16*NL) + local_worker_idx

    # Call C kernel: u64 getfactors_worker_main(u64 global_worker_idx, u64 arena_base)
    mv    a1, t0
    call  getfactors_worker_main

    # Store 64-bit result at _start + 0x11000 + 8 * local_worker_idx
    csrr  a1, mhartid
    la    t0, _start
    ld    t1, 0x7F8(t0)
    sub   t1, a1, t1             # local_worker_idx
    slli  t2, t1, 3
    li    t3, 0x11000
    add   t3, t0, t3
    add   t2, t3, t2
    sd    a0, 0(t2)

    # Clean that line out to unit RAM (the 16 workers of a lane share one
    # 128-byte result line) so the unit controller sees a witness at once and
    # can stop the workers that are still sweeping their partitions.
    cbo.clean (t2)
    fence rw, rw

    # Ring lane doorbell: 0x0200C000 + 8 * (local_worker_idx & 15)
    andi  t1, t1, 15
    slli  t1, t1, 3
    li    t2, 0x0200C000
    add   t1, t1, t2
    sd    a1, 0(t1)

1:  wfi
    j     1b
