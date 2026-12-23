# Lane directed test: run by all 16 workers of a lane at once (tb_lane +workers=16).
#
# Every worker checks, on its own and against the others:
#   1. its own software interrupt through the lane's MSIP registers
#   2. its own timer interrupt through its MTIMECMP and WFI
#   3. LR/SC and AMOADD on shared counters, then a barrier: totals must be exact
#   4. cbo.clean / cbo.flush / cbo.inval on a private line keep the data written
#      (inval right after clean: nothing dirty is dropped)
#   5. a doorbell to the controller (tb checks DOORBELL bits and values after)
#   6. a device-region access fault (AMO to MTIME) is reported, with mtval
# Pass: writes 1 to tohost + 8 * mhartid.  Fail: (line << 1) | 1 there.

    .equ NW,        16
    .equ MSIP,      0x02000000
    .equ MTIMECMP,  0x02004000
    .equ MTIME,     0x0200BFF8
    .equ DOORBELL,  0x0200C000
    .equ ROUNDS,    40

#define FAIL  li a0, __LINE__; j fail

    .section .text.init
    .globl _start
_start:
    csrr  s11, mhartid
    la    t0, trap
    csrw  mtvec, t0
    li    s10, 0                  # interrupt / exception record: cause
    li    s9, 0                   #                               mtval

# ---- 1. software interrupt ----------------------------------------------
    li    t0, 8                   # MSIE
    csrw  mie, t0
    csrsi mstatus, 8              # MIE
    li    t1, MSIP
    slli  t2, s11, 2
    add   s8, t1, t2              # this worker's MSIP
    li    t0, 1
    sw    t0, 0(s8)
    li    t3, 1000
1:  li    t0, 0x8000000000000003
    beq   s10, t0, 2f
    addi  t3, t3, -1
    bnez  t3, 1b
    FAIL
2:  lw    t0, 0(s8)
    bnez  t0, fail_msip

# ---- 2. timer interrupt ---------------------------------------------------
    li    s10, 0
    li    t0, 0x80                # MTIE only
    csrw  mie, t0
    li    t1, MTIMECMP
    slli  t2, s11, 3
    add   s7, t1, t2              # this worker's MTIMECMP
    li    t1, MTIME
    ld    t0, 0(t1)
    addi  t0, t0, 60
    sd    t0, 0(s7)
    wfi
    li    t0, 0x8000000000000007
    bne   s10, t0, fail_mtip
    csrw  mie, zero

# ---- 3. shared counters and a barrier -------------------------------------
    la    s1, sc_count
    la    s2, amo_count
    li    s3, ROUNDS
3:  lr.d  t0, (s1)
    addi  t0, t0, 1
    sc.d  t1, t0, (s1)
    bnez  t1, 3b
    li    t0, 1
    amoadd.w zero, t0, (s2)
    addi  s3, s3, -1
    bnez  s3, 3b
    la    t1, arrive
    li    t0, 1
    amoadd.d zero, t0, (t1)
    li    t2, NW
4:  ld    t0, 0(t1)
    bne   t0, t2, 4b
    ld    t0, 0(s1)
    li    t2, NW * ROUNDS
    bne   t0, t2, fail_sc
    lw    t0, 0(s2)
    bne   t0, t2, fail_amo

# ---- 4. CBO on a private line ---------------------------------------------
    la    s4, priv
    slli  t0, s11, 7
    add   s4, s4, t0              # 128-byte line of this worker
    li    t1, 0x5A5A000000000000
    or    t1, t1, s11
    sd    t1, 8(s4)
    cbo.clean (s4)
    ld    t0, 8(s4)
    bne   t0, t1, fail_cbo
    cbo.inval (s4)                # clean: nothing to lose
    ld    t0, 8(s4)
    bne   t0, t1, fail_cbo
    addi  t1, t1, 1
    sd    t1, 120(s4)
    cbo.flush (s4)
    ld    t0, 120(s4)
    bne   t0, t1, fail_cbo
    ld    t0, 8(s4)
    addi  t0, t0, 1
    bne   t0, t1, fail_cbo

# ---- 5. doorbell ----------------------------------------------------------
    li    t1, DOORBELL
    slli  t2, s11, 3
    add   t1, t1, t2
    li    t0, 0xD0000000
    or    t0, t0, s11
    sd    t0, 0(t1)
    ld    t2, 0(t1)
    bne   t2, t0, fail_db

# ---- 6. AMO to the device region faults ------------------------------------
    li    s10, 0
    li    t1, MTIME
    amoadd.d zero, t0, (t1)
    li    t0, 7                   # store/AMO access fault
    bne   s10, t0, fail_dev
    bne   s9, t1, fail_dev

    li    t0, 1
    j     done

fail_msip: FAIL
fail_mtip: FAIL
fail_sc:   FAIL
fail_amo:  FAIL
fail_cbo:  FAIL
fail_db:   FAIL
fail_dev:  FAIL
fail:
    slli  t0, a0, 1
    ori   t0, t0, 1
done:
    la    t1, tohost
    slli  t2, s11, 3
    add   t1, t1, t2
    sd    t0, 0(t1)
5:  j     5b

# interrupts: record the cause and silence the source; exceptions: record, skip
    .align 2
trap:
    csrr  s10, mcause
    csrr  s9, mtval
    bltz  s10, 1f
    csrr  t5, mepc
    addi  t5, t5, 4               # the faulting AMO is 4 bytes
    csrw  mepc, t5
    mret
1:  li    t5, 0x8000000000000003
    bne   s10, t5, 2f
    sw    zero, 0(s8)             # clear MSIP
    mret
2:  li    t5, -1
    sd    t5, 0(s7)               # timer: push MTIMECMP out
    mret

    .section .tohost, "aw"
    .align 7
    .globl tohost
tohost: .fill NW, 8, 0
    .data
    .align 7
sc_count:  .dword 0
    .align 7
amo_count: .dword 0
    .align 7
arrive:    .dword 0
    .align 7
priv:      .fill NW * 16, 8, 0
