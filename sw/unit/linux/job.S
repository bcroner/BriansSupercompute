# Lane job used from Linux (lanerun): linked at JOB_PA (top of HBM), run by every worker.
#   JOB_PA + 0x7F8: hart id of worker 0 of lane 0 (written by lanerun)
#   JOB_PA + 0x1000 + 8 * i: result of worker i (i = hart id - that base)
# Each worker computes f(hart id) (as lanerun does), stores it, and rings its
# lane's doorbell with its hart id.
    .equ ROUNDS, 300
    .section .text
    .globl _start
_start:
    csrr  a1, mhartid
    li    a0, 0
    li    t5, 0
    li    t6, ROUNDS
1:  mul   t3, t5, a1
    srli  t4, t5, 1
    xor   t3, t3, t4
    add   a0, a0, t3
    addi  t5, t5, 1
    bne   t5, t6, 1b
    la    t0, _start
    ld    t1, 0x7F8(t0)
    sub   t1, a1, t1              # i
    slli  t2, t1, 3
    add   t2, t2, t0
    li    t3, 0x1000
    add   t2, t2, t3
    sd    a0, 0(t2)
    andi  t1, t1, 15              # worker index in its lane
    slli  t1, t1, 3
    li    t2, 0x0200C000          # the lane's DOORBELL registers
    add   t1, t1, t2
    sd    a1, 0(t1)
2:  wfi
    j     2b
