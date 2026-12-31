# Unit bare-metal test: NL lane controllers each drive their own lane at the
# same time; the unit controller (hart 0) waits for all of them and reports.
#
# Lane controller k (hart k + 1), run twice per lane (the second run checks
# that a lane can be stopped, reset and started again):
#   1. RESET_PC = job, RUN = all 16 workers
#   2. wait until all 16 doorbells are pending (each worker rings its own)
#   3. stop the workers, CMD = clean all, wait for the engine
#   4. check every worker's result word in RAM and its doorbell value,
#      clear the doorbells (W1C) and check they cleared
# Each worker computes f(id) for its hart id, writes it to results[id - NL - 1]
# (through its lane's cache) and rings its doorbell with id. The first run's
# job and results are in unit RAM, the second run's in the HBM partition.
# Hart 0 also checks loads, stores, AMOs and LR/SC in HBM (both ends of it).
# Every controller also adds to two counters in HBM, one with LR/SC and one with
# AMOs, against the others and the lanes; computes f with a copy that runs from
# HBM; and hart 0 rewrites code in HBM and runs it, then runs in S mode with its
# page table in HBM.
# Device writes are followed by fence o,i before a device read (RVWMO: an
# OoO controller may otherwise read before the write is performed).
# Pass: finisher 0x5555. Fail: finisher 0x3333 | line << 16 (tohost-style: line of the failed check).

    .equ NL_MAX,   16
    .equ LANES,    0x20000000
    .equ RUN,      0x000
    .equ RESET_PC, 0x008
    .equ STATUS,   0x010
    .equ DOORBELL, 0x018
    .equ CMD,      0x028
    .equ DB_VAL,   0x100
    .equ FINISHER, 0x00100000
    .equ ROUNDS,   300
    .equ ADDS,     40

#ifndef NL
#define NL 2
#endif
#ifndef HBM_BYTES
#define HBM_BYTES (64 << 20)
#endif

#define FAIL li a0, __LINE__; j fail

    .section .text.init
    .globl _start
_start:
    csrr  s0, mhartid
    beqz  s0, unit_controller
    li    t0, NL
    bgtu  s0, t0, park
    addi  s1, s0, -1              # s1 = lane index k
    li    s2, LANES
    slli  t0, s1, 20
    add   s2, s2, t0              # s2 = this lane's registers
    call  hbm_shared
    li    s6, 2                   # runs
run_lane:
    # clear this lane's result words (the lane's cache holds none of them: it was
    # cleaned and stopped, or never run)
    la    t0, results
    la    s5, job
    li    t1, 1
    bne   s6, t1, 6f
    ld    t0, ptr_results_hbm     # second run: in HBM
    ld    s5, ptr_job_hbm
6:  slli  t1, s1, 7               # 16 words per lane
    add   s3, t0, t1              # s3 = results of this lane
    li    t2, 16
1:  sd    zero, 0(s3)
    addi  s3, s3, 8
    addi  t2, t2, -1
    bnez  t2, 1b
    addi  s3, s3, -128
    // if this is the second run, invalidate the lane's cached copies of the results
    li    t0, 4
    sd    t0, CMD(s2)
    fence o, i                    # the register write before the next read
2:  ld    t0, STATUS(s2)
    srli  t0, t0, 16
    andi  t0, t0, 1
    bnez  t0, 2b

    sd    s5, RESET_PC(s2)
    li    t0, 0xFFFF
    sd    t0, RUN(s2)
    fence o, i                    # the register write before the next read
3:  ld    t0, DOORBELL(s2)
    li    t1, 0xFFFF
    bne   t0, t1, 3b
    sd    zero, RUN(s2)
    li    t0, 2                   # clean all
    sd    t0, CMD(s2)
    fence o, i                    # the register write before the next read
4:  ld    t0, STATUS(s2)
    srli  t0, t0, 16
    andi  t0, t0, 1
    bnez  t0, 4b

    # check: worker w of lane k has hart id NL + 1 + 16k + w
    li    s4, 0                   # w
5:  slli  t0, s1, 4
    add   t0, t0, s4
    addi  a1, t0, NL + 1          # a1 = hart id
    call  f
    slli  t1, s4, 3
    add   t1, t1, s3
    ld    t2, 0(t1)
    bne   t2, a0, fail_result
    addi  t1, s2, DB_VAL
    slli  t0, s4, 3
    add   t1, t1, t0
    ld    t2, 0(t1)
    bne   t2, a1, fail_dbval
    addi  s4, s4, 1
    li    t0, 16
    bne   s4, t0, 5b
    li    t0, 0xFFFF
    sd    t0, DOORBELL(s2)        # W1C
    fence o, i                    # the register write before the next read
    ld    t0, DOORBELL(s2)
    bnez  t0, fail_w1c
    addi  s6, s6, -1
    bnez  s6, run_lane

    la    t0, lanes_done
    li    t1, 1
    amoadd.d zero, t1, (t0)
park:
    wfi
    j     park

fail_result: FAIL
fail_dbval:  FAIL
fail_w1c:    FAIL
fail_hbm:    FAIL
fail_counter: FAIL
fail_code:   FAIL
fail_smode:  FAIL
fail:
    slli  a0, a0, 16
    li    t0, 0x3333
    or    a0, a0, t0
    li    t1, FINISHER
    sw    a0, 0(t1)
1:  j     1b

unit_controller:
    call  hbm_shared
    li    s1, 0
    ld    s2, ptr_hbm_lo
    li    s3, HBM_BYTES - 64
    add   s3, s2, s3              # s3 = near the top of HBM
    li    t0, 0x0123456789ABCDEF
    sd    t0, 0(s2)
    sd    t0, 56(s3)
    ld    t1, 0(s2)
    bne   t1, t0, fail_hbm
    ld    t1, 56(s3)
    bne   t1, t0, fail_hbm
    li    t2, 5
    amoadd.d t1, t2, (s2)
    bne   t1, t0, fail_hbm
    ld    t1, 0(s2)
    add   t0, t0, t2
    bne   t1, t0, fail_hbm
    lr.d  t1, (s3)
    addi  t1, t1, 1
    sc.d  t2, t1, (s3)
    bnez  t2, fail_hbm
    sw    zero, 4(s3)
    ld    t2, 0(s3)
    srli  t2, t2, 32
    bnez  t2, fail_hbm
    la    t0, lanes_done
    li    t1, NL
1:  ld    t2, 0(t0)
    bne   t2, t1, 1b

    # the counters every controller added to
    ld    t0, ptr_counters
    li    t1, (NL + 1) * ADDS
    ld    t2, 0(t0)
    bne   t2, t1, fail_counter
    ld    t2, 8(t0)
    bne   t2, t1, fail_counter

    # code in HBM, rewritten and run again
    ld    s4, ptr_patch
    jalr  s4
    li    t0, 1
    bne   a0, t0, fail_code
    lw    t0, 8(s4)               # the replacement instruction
    sw    t0, 0(s4)
    fence.i
    jalr  s4
    li    t0, 2
    bne   a0, t0, fail_code

    # S mode, its page table in HBM: 1 GB identity pages for the devices, RAM and HBM
    ld    s4, ptr_root
    li    t0, 0xCF                # V R W X A D
    sd    t0, 0(s4)
    li    t1, 0x20000000          # 0x8000_0000 >> 2
    or    t1, t1, t0
    sd    t1, 16(s4)
    li    t1, 0x40000000          # 0x1_0000_0000 >> 2
    or    t1, t1, t0
    sd    t1, 32(s4)
    li    t0, -1
    csrw  pmpaddr0, t0
    li    t0, 0x1F
    csrw  pmpcfg0, t0
    srli  t1, s4, 12
    li    t0, 8
    slli  t0, t0, 60
    or    t0, t0, t1
    csrw  satp, t0
    sfence.vma
    la    t0, 3f
    csrw  mtvec, t0
    la    t0, 2f
    csrw  mepc, t0
    li    t0, 3 << 11
    csrc  mstatus, t0
    li    t0, 1 << 11
    csrs  mstatus, t0
    mret
2:  li    a1, 5                   # S mode: run f from HBM, store there, come back
    ld    t0, ptr_f_hbm
    jalr  t0
    ld    t1, ptr_counters
    sd    a0, 16(t1)
    ecall
    .align 2
3:  csrr  t0, mcause
    li    t1, 9                   # ecall from S
    bne   t0, t1, fail_smode
    csrw  satp, zero
    sfence.vma
    li    a1, 5
    call  f
    ld    t1, ptr_counters
    ld    t2, 16(t1)
    bne   t2, a0, fail_smode

    li    t0, 0x5555
    li    t1, FINISHER
    sw    t0, 0(t1)
2:  j     2b

# Every controller at once, on HBM: ADDS increments with LR/SC, ADDS with
# amoadd, then f from its copy in HBM against f from RAM.
hbm_shared:
    mv    s11, ra
    ld    t0, ptr_counters
    li    t1, ADDS
1:  lr.d  t2, (t0)
    addi  t2, t2, 1
    sc.d  t3, t2, (t0)
    bnez  t3, 1b
    addi  t1, t1, -1
    bnez  t1, 1b
    addi  t0, t0, 8
    li    t1, ADDS
    li    t2, 1
2:  amoadd.d zero, t2, (t0)
    addi  t1, t1, -1
    bnez  t1, 2b
    csrr  a1, mhartid
    ld    t0, ptr_f_hbm
    jalr  t0
    mv    s10, a0
    call  f
    bne   a0, s10, fail_code
    mv    ra, s11
    ret

# a0 = f(a1): sum over i < ROUNDS of (i * id) xor (i >> 1); RV64IM only (controllers and workers)
f:
    li    a0, 0
    li    t5, 0
    li    t6, ROUNDS
1:  mul   t3, t5, a1
    srli  t4, t5, 1
    xor   t3, t3, t4
    add   a0, a0, t3
    addi  t5, t5, 1
    bne   t5, t6, 1b
    ret

.macro JOB results_sym
    csrr  a1, mhartid
    li    a0, 0                   # a0 = f(a1), inline: the HBM copy cannot reach f in RAM
    li    t5, 0
    li    t6, ROUNDS
2:  mul   t3, t5, a1
    srli  t4, t5, 1
    xor   t3, t3, t4
    add   a0, a0, t3
    addi  t5, t5, 1
    bne   t5, t6, 2b
    addi  t0, a1, -(NL + 1)
    slli  t0, t0, 3
    la    t1, \results_sym
    add   t1, t1, t0
    sd    a0, 0(t1)
    addi  t0, a1, -(NL + 1)
    andi  t0, t0, 15              # worker index in its lane
    slli  t0, t0, 3
    li    t1, 0x0200C000          # the lane's DOORBELL registers
    add   t1, t1, t0
    sd    a1, 0(t1)
1:  wfi
    j     1b

.endm

# ---------------- the workers' program (one copy in RAM, one in HBM) ----------------
    .align 7
job:
    JOB results
    .data
    .align 7
lanes_done: .dword 0
    .align 7
results:    .fill 16 * NL_MAX, 8, 0
ptr_job_hbm:     .dword job_hbm
ptr_results_hbm: .dword results_hbm
ptr_hbm_lo:      .dword hbm_lo
ptr_counters:    .dword counters
ptr_f_hbm:       .dword f_hbm
ptr_patch:       .dword patch
ptr_root:        .dword root

    .section .hbm, "awx"
hbm_lo:      .fill 16, 8, 0
    .align 7
job_hbm:
    JOB results_hbm
    .align 7
results_hbm: .fill 16 * NL_MAX, 8, 0
counters:    .fill 16, 8, 0
    .align 2
f_hbm:                            # f, to run from HBM
    li    a0, 0
    li    t5, 0
    li    t6, ROUNDS
1:  mul   t3, t5, a1
    srli  t4, t5, 1
    xor   t3, t3, t4
    add   a0, a0, t3
    addi  t5, t5, 1
    bne   t5, t6, 1b
    ret
    .option push
    .option norvc
    .align 6
patch:                            # returns 1; with its first word replaced by its third, 2
    li    a0, 1
    ret
    li    a0, 2
    .option pop
    .align 12
root:        .fill 512, 8, 0
