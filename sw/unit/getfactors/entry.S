// Worker entry: work out this worker's index, give it its stack, run the
// getfactors solver on its partition, leave the result in the arena and ring
// the lane doorbell. See sat3_arena.h for the layout.
#include "sat3_arena.h"

    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    la    t0, _start
    li    t1, ARENA_BASE_HART           # offsets are past a 12-bit immediate
    add   t1, t0, t1
    ld    t1, 0(t1)                     # hart id of worker 0 of this unit
    sub   a0, a0, t1                    # local worker index, 0 .. 16*NL - 1

    # stack: ARENA_STACKS + ARENA_STACK_SZ * local, growing down
    li    t2, ARENA_STACK_SZ
    mul   t2, a0, t2
    li    t3, ARENA_STACKS + ARENA_STACK_SZ - 16
    add   sp, t0, t3
    add   sp, sp, t2

    li    t4, ARENA_BASE_IDX
    add   t4, t0, t4
    ld    t4, 0(t4)
    add   a0, a0, t4                    # global worker index = this unit's base + local
    mv    a1, t0
    call  getfactors_worker_main        # u64 (global worker index, arena base)

    # result: ARENA_RESULTS + 8 * local
    csrr  a1, mhartid
    la    t0, _start
    li    t1, ARENA_BASE_HART
    add   t1, t0, t1
    ld    t1, 0(t1)
    sub   t1, a1, t1                    # local worker index
    slli  t2, t1, 3
    li    t3, ARENA_RESULTS
    add   t3, t0, t3
    add   t2, t3, t2
    sd    a0, 0(t2)

    # doorbell of this worker's lane slot: 0x0200C000 + 8 * (local & 15)
    andi  t1, t1, 15
    slli  t1, t1, 3
    li    t2, 0x0200C000
    add   t1, t1, t2
    sd    a1, 0(t1)

1:  wfi
    j     1b
