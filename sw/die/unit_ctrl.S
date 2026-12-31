# Unit controller program for the die run (loaded by the host at 0x8000_0000
# in every unit). Hart 0 (the unit controller):
#
#   1. reads its first global worker index from MBOX_IN (set by its die controller),
#   2. copies the instance from die HBM, through its row's mega-lane cache,
#      into the worker arena (0x8002_0000 + 0x10800),
#   3. runs all NL lanes (16 * NL workers) on the getfactors worker program the
#      host put at 0x8002_0000, waits for every doorbell, cleans the lanes,
#   4. picks a satisfying assignment from the workers' results, if any,
#   5. writes it to its slot in HBM, flushes that line out of the mega-lane
#      cache, puts it in MBOX_OUT and stops through the finisher.
# The lane controllers (harts 1 .. NL), meanwhile, each read the instance from
# HBM themselves (so NL + 1 controllers contend for the unit's die port while
# the lanes run) and leave a checksum; hart 0 checks every one against its own
# copy and fails the unit (finisher code 1) on a mismatch.
#include "../unit/getfactors/sat3_arena.h"

    .equ CHK,      0x80010000      # checksum of lane controller k at CHK + 8k, its flag at CHK + 0x100 + 8k
    .equ FINISHER, 0x00100000
    .equ LANES,    0x20000000
    .equ ARENA,    0x80020000
    .equ J_ABORT,  0x10020         # in HBM: a unit found a witness, stop (sw/die/die.h)

    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    bnez  a0, checker

    li    s10, 0x4000000000        # die HBM, through the mega-lane cache
    li    s11, 0x7F00000000        # this unit's die registers

    # 1. partition and hart numbering for the workers
    li    s3, ARENA
    ld    t0, 0x00(s11)            # MBOX_IN: first global worker index
    li    t1, ARENA_BASE_IDX
    add   t1, s3, t1
    sd    t0, 0(t1)
    li    t0, NL + 1
    li    t1, ARENA_BASE_HART
    add   t1, s3, t1
    sd    t0, 0(t1)
    li    t1, ARENA_ABORT          # nobody has a witness yet
    add   t1, s3, t1
    sd    zero, 0(t1)

    # 2. instance: 4 header doublewords, then num_clauses doublewords
    li    t1, ARENA_HEADER
    add   s4, s3, t1               # destination
    mv    t2, s10                  # source: HBM + 0 (J_INSTANCE)
    li    t3, 4
1:  ld    t0, 0(t2)
    sd    t0, 0(s4)
    addi  t2, t2, 8
    addi  s4, s4, 8
    addi  t3, t3, -1
    bnez  t3, 1b
    li    t1, ARENA_HEADER
    add   t1, s3, t1
    lwu   t3, 4(t1)                # num_clauses
    beqz  t3, 3f
2:  ld    t0, 0(t2)
    sd    t0, 0(s4)
    addi  t2, t2, 8
    addi  s4, s4, 8
    addi  t3, t3, -1
    bnez  t3, 2b
3:  fence rw, rw

    # 3. all lanes at once
    li    s6, 0                    # abort-poll counter
    li    s0, 0
    li    s1, NL
4:  slli  t0, s0, 20
    li    t1, LANES
    add   s2, t1, t0               # lane s0's registers
    li    t0, 4                    # CMD 4: invalidate the lane cache
    sd    t0, 0x28(s2)
    fence iorw, iorw
5:  ld    t0, 0x10(s2)
    srli  t0, t0, 16
    andi  t0, t0, 1
    bnez  t0, 5b
    li    t0, 0xFFFF
    sd    t0, 0x18(s2)             # clear the doorbells
    sd    s3, 0x08(s2)             # RESET_PC = ARENA
    fence iorw, iorw
    li    t0, 0xFFFF
    sd    t0, 0x00(s2)             # RUN all 16 workers
    fence iorw, iorw
    addi  s0, s0, 1
    blt   s0, s1, 4b

    li    s0, 0
    li    t4, 0xFFFF
6:  slli  t0, s0, 20
    li    t1, LANES
    add   s2, t1, t0
7:  ld    t0, 0x18(s2)             # every doorbell rung
    beq   t0, t4, 71f
    # another unit may have found a witness: now and then re-read J_ABORT from
    # HBM past the mega-lane cache (this row may hold a stale copy) and pass it
    # to the lanes. Rarely: every unit controller of the die shares the mesh
    # with its own lanes' refills.
    addi  s6, s6, 1
    andi  t1, s6, 0x7FF
    bnez  t1, 7b
    li    t1, J_ABORT
    sd    t1, 0x18(s11)            # ML_FLUSH: drop this row's copy of the line
    add   t1, s10, t1
    ld    t1, 0(t1)
    beqz  t1, 7b
    li    t2, ARENA_ABORT
    add   t2, s3, t2
    sd    t1, 0(t2)                # the L1D is write-through, so unit RAM has it
    fence rw, rw
    j     7b
71:
    sd    zero, 0x00(s2)           # stop the workers
    fence iorw, iorw
    li    t0, 2                    # CMD 2: clean the lane cache to unit RAM
    sd    t0, 0x28(s2)
    fence iorw, iorw
8:  ld    t0, 0x10(s2)
    srli  t0, t0, 16
    andi  t0, t0, 1
    bnez  t0, 8b
    addi  s0, s0, 1
    blt   s0, s1, 6b
    fence iorw, iorw

    # all lane-controller checksums must equal the checksum of this copy
    li    t1, ARENA_HEADER
    add   t2, s3, t1
    lwu   t3, 4(t2)
    addi  t3, t3, 4
    call  checksum                 # a0 = checksum of t3 doublewords at t2
    li    s5, 0                    # failures
    li    t5, 1
    li    t6, CHK
11: slli  t0, t5, 3
    add   t0, t0, t6
12: ld    t1, 0x100 - 8(t0)        # flag of lane controller t5
    beqz  t1, 12b
    ld    t1, -8(t0)
    beq   t1, a0, 13f
    addi  s5, s5, 1
13: addi  t5, t5, 1
    li    t1, NL
    ble   t5, t1, 11b

    # 4. results at ARENA + ARENA_RESULTS: (1 << 63) | Z for a satisfying assignment, else 0
    li    t1, ARENA_RESULTS
    add   t0, s3, t1
    li    t2, 0
    slli  t3, s1, 4                # 16 * NL workers
    li    a1, 0
9:  ld    t4, 0(t0)
    bgez  t4, 10f
    mv    a1, t4
10: addi  t0, t0, 8
    addi  t2, t2, 1
    blt   t2, t3, 9b

    # 5. report: HBM slot J_RESULTS + 8 * UNIT_ID, flushed to HBM; mailbox; finisher
    bgez  a1, 15f                  # a witness? tell the other units to stop
    li    t0, J_ABORT
    add   t1, s10, t0
    li    t2, 1
    sd    t2, 0(t1)
    sd    t0, 0x18(s11)            # ML_FLUSH: push it out to HBM
15: ld    t0, 0x20(s11)            # UNIT_ID
    slli  t0, t0, 3
    li    t1, 0x20000
    add   t0, t0, t1               # HBM offset of the slot
    add   t1, s10, t0
    sd    a1, 0(t1)                # into the mega-lane cache (write-allocate)
    sd    t0, 0x18(s11)            # ML_FLUSH: write it back to HBM and drop it
    sd    a1, 0x08(s11)            # MBOX_OUT
    fence iorw, iorw
    li    t1, FINISHER
    li    t2, 0x5555
    beqz  s5, 14f
    li    t2, 0x13333              # code 1: a lane controller read different instance data
14: sw    t2, 0(t1)

park:
    wfi
    j     park

# lane controller k: checksum the instance straight from die HBM (through the mega-lane)
checker:
    li    t2, 0x4000000000
    ld    t3, 0(t2)                # num_vars | num_clauses << 32
    srli  t3, t3, 32
    addi  t3, t3, 4
    call  checksum
    li    t6, CHK
    csrr  t1, mhartid
    slli  t1, t1, 3
    add   t1, t1, t6
    sd    a0, -8(t1)
    fence rw, rw
    li    t0, 1
    sd    t0, 0x100 - 8(t1)
    j     park

# a0 = fold of t3 doublewords from t2 (rotate left by 1, xor); clobbers t0, t2, t3, t4
checksum:
    li    a0, 0
1:  ld    t0, 0(t2)
    slli  t4, a0, 1
    srli  a0, a0, 63
    or    a0, a0, t4
    xor   a0, a0, t0
    addi  t2, t2, 8
    addi  t3, t3, -1
    bnez  t3, 1b
    ret
