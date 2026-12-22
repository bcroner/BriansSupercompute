# SPDX-License-Identifier: AGPL-3.0-or-later
# Directed test of the worker core: what the official riscv-tests don't reach.
#
#   A  fetch PMP: a 32-bit instruction whose upper half lies in a non-executable
#      region (fault reports the upper half's address); a jump into it
#   B  data PMP: partial match of an NA4 entry (fails even in M), read-only,
#      no-access and unmatched regions from U, atomics needing R and W, LR on
#      read-only, MPRV
#   C  cache-block operations: illegal in U without menvcfg, PMP-checked with it
#   D  counters from U under mcounteren; M CSRs and MRET from U; ECALL, EBREAK
#   E  WFI: illegal in U with TW; in M it sleeps until mip & mie, then retires
#   F  interrupts: timer, software, external; priority 11 > 3 > 7; vectored
#      mtvec; taken in U even with mstatus.MIE = 0
#   G  a locked PMP entry binds M mode and ignores writes
#
# Every trap must match the next entry of the expected-trap list {mcause,
# mtval (-1: any), resume}. An exception with resume 0 skips the faulting
# instruction and returns to the same mode; otherwise it resumes at that label
# in M mode. Interrupts clear their source and return to the interrupted code.
# Pass writes 1 to tohost; fail writes (line << 1) | 1.

    .equ MSIP,     0x02000000
    .equ MTIMECMP, 0x02004000
    .equ MTIME,    0x0200BFF8
    .equ MEIPREG,  0x0C000000
    .equ NAPOT, 0x18
    .equ IRQ, 0x8000000000000000

#define FAIL_IF(cond_insn) cond_insn
#define CHECK(line) li a0, line

    # expected traps: point at a list of {mcause, mtval (-1: any), resume}
    .macro EXPECT list, list_end
    la    t0, \list
    la    t1, exp_ptr
    sd    t0, 0(t1)
    la    t0, \list_end
    sd    t0, 8(t1)
    .endm
    # all expected traps seen?
    .macro DONE line
    la    t1, exp_ptr
    ld    t0, 0(t1)
    ld    t2, 8(t1)
    li    a0, \line
    bne   t0, t2, fail
    .endm
    # enter U mode at a label
    .macro TO_U label
    la    t0, \label
    csrw  mepc, t0
    li    t0, 0x1800
    csrc  mstatus, t0
    mret
    .endm
    .macro NAPOT_ADDR reg, base, size
    li    \reg, (\base >> 2) | (\size / 8 - 1)
    .endm

    .section .text.init
    .globl _start
_start:
    la    t0, trap
    csrw  mtvec, t0
    la    t0, save
    csrw  mscratch, t0

    # ================= A: fetch PMP =================
    NAPOT_ADDR t0, 0x80010000, 32
    csrw  pmpaddr0, t0
    NAPOT_ADDR t0, 0x80010020, 32
    csrw  pmpaddr1, t0
    NAPOT_ADDR t0, 0x80000000, 0x100000
    csrw  pmpaddr2, t0
    li    t0, (NAPOT | 5) | ((NAPOT | 1) << 8) | ((NAPOT | 7) << 16)
    csrw  pmpcfg0, t0
    EXPECT list_a1, list_a1_end
    TO_U  ufetch                         # runs 15 C.NOPs, then the straddling instruction
a1_done:
    DONE  __LINE__
    EXPECT list_a2, list_a2_end
    li    t0, 0x80010020
    csrw  mepc, t0
    li    t0, 0x1800
    csrc  mstatus, t0
    mret                                 # jump straight into the non-executable region
a2_done:
    DONE  __LINE__

    # ================= B: data PMP =================
    li    t0, (0x80100000 >> 2)
    csrw  pmpaddr0, t0                   # NA4 at 0x8010_0000, R
    NAPOT_ADDR t0, 0x80100000, 0x1000
    csrw  pmpaddr1, t0                   # 4 KB, R
    NAPOT_ADDR t0, 0x80101000, 0x1000
    csrw  pmpaddr3, t0                   # 4 KB, no access
    li    t0, (0x10 | 1) | ((NAPOT | 1) << 8) | ((NAPOT | 7) << 16) | (NAPOT << 24)
    csrw  pmpcfg0, t0
    EXPECT list_b1, list_b1_end
    li    a1, 0x80100000
    ld    a2, 0(a1)                      # M: 8 bytes, only 4 inside the NA4 entry: fault
b1_done:
    DONE  __LINE__
    li    a1, 0x80100000
    lw    a2, 0(a1)                      # M: fully inside, unlocked: allowed
    li    a1, 0x80101000
    ld    a2, 0(a1)                      # M: unlocked no-access entry: allowed
    EXPECT list_b2, list_b2_end
    TO_U  u_data
b2_done:
    DONE  __LINE__
    # MPRV: M loads with U privilege
    EXPECT list_b3, list_b3_end
    li    t0, 0x1800
    csrc  mstatus, t0                    # MPP = U
    li    t0, 1 << 17
    csrs  mstatus, t0                    # MPRV
    li    a1, 0x80101000
    ld    a2, 0(a1)                      # fault: checked as U
b3_done:
    DONE  __LINE__
    li    t0, 1 << 17
    csrs  mstatus, t0
    li    t0, 0x1800
    csrs  mstatus, t0                    # MPP = M: checked as M, allowed
    li    a1, 0x80101000
    ld    a2, 0(a1)
    li    t0, 1 << 17
    csrc  mstatus, t0

    # ================= C: cache-block operations =================
    csrwi 0x30A, 0                       # menvcfg: CBIE = 0, CBCFE = 0
    EXPECT list_c1, list_c1_end
    TO_U  u_cbo_off
c1_done:
    DONE  __LINE__
    li    t0, 0x50                       # CBCFE = 1, CBIE = 01
    csrw  0x30A, t0
    csrr  t1, 0x30A
    li    a0, __LINE__
    bne   t0, t1, fail
    li    t0, 0x20                       # CBIE = 10 is reserved: reads back 00
    csrw  0x30A, t0
    csrr  t1, 0x30A
    li    a0, __LINE__
    bnez  t1, fail
    li    t0, 0x50
    csrw  0x30A, t0
    EXPECT list_c2, list_c2_end
    TO_U  u_cbo_on
c2_done:
    DONE  __LINE__
    li    a1, 0x80101000
    cbo.flush (a1)                       # M: allowed regardless of menvcfg

    # ================= D: counters, privileged instructions =================
    csrwi mcounteren, 0
    EXPECT list_d1, list_d1_end
    TO_U  u_counters_off
d1_done:
    DONE  __LINE__
    csrwi mcounteren, 7
    EXPECT list_d2, list_d2_end
    TO_U  u_counters_on
d2_done:
    DONE  __LINE__
    EXPECT list_d3, list_d3_end
    ebreak
d3_done:
    DONE  __LINE__
    EXPECT list_d4, list_d4_end
    ecall
d4_done:
    DONE  __LINE__

    # ================= E: WFI =================
    li    t0, 1 << 21
    csrs  mstatus, t0                    # TW
    EXPECT list_e1, list_e1_end
    TO_U  u_wfi
e1_done:
    DONE  __LINE__
    li    t0, 1 << 21
    csrc  mstatus, t0
    csrci mstatus, 8                     # MIE = 0: WFI wakes but takes no interrupt
    li    t0, 1 << 7
    csrw  mie, t0
    li    t1, MTIME
    ld    t2, 0(t1)
    addi  t2, t2, 300
    li    t1, MTIMECMP
    sd    t2, 0(t1)
    wfi                                  # sleeps until the timer fires
    li    t1, MTIMECMP
    li    t2, -1
    sd    t2, 0(t1)
    csrw  mie, zero

    # ================= F: interrupts =================
    # timer, in M with MIE
    EXPECT list_f1, list_f1_end
    li    t0, 1 << 7
    csrw  mie, t0
    li    t1, MTIME
    ld    t2, 0(t1)
    addi  t2, t2, 100
    li    t1, MTIMECMP
    sd    t2, 0(t1)
    csrsi mstatus, 8
1:  la    t1, exp_ptr                    # spin until the handler has seen it
    ld    t0, 0(t1)
    ld    t2, 8(t1)
    bne   t0, t2, 1b
    csrci mstatus, 8
    # software and external
    EXPECT list_f2, list_f2_end
    li    t0, (1 << 3) | (1 << 11)
    csrw  mie, t0
    csrsi mstatus, 8
    li    t1, MSIP
    li    t2, 1
    sw    t2, 0(t1)
1:  la    t1, exp_ptr
    ld    t0, 0(t1)
    la    t2, list_f2 + 24
    bne   t0, t2, 1b
    li    t1, MEIPREG
    li    t2, 1
    sw    t2, 0(t1)
1:  la    t1, exp_ptr
    ld    t0, 0(t1)
    ld    t2, 8(t1)
    bne   t0, t2, 1b
    csrci mstatus, 8
    # priority: all three pending, then enable
    EXPECT list_f3, list_f3_end
    li    t1, MSIP
    li    t2, 1
    sw    t2, 0(t1)
    li    t1, MEIPREG
    sw    t2, 0(t1)
    li    t1, MTIMECMP
    sd    zero, 0(t1)
    li    t0, (1 << 3) | (1 << 7) | (1 << 11)
    csrw  mie, t0
    csrsi mstatus, 8                     # all three taken here, highest first
    nop
    nop
    csrci mstatus, 8
    DONE  __LINE__
    # vectored mtvec: the timer goes to base + 4 * 7
    la    t0, vec_table
    ori   t0, t0, 1
    csrw  mtvec, t0
    EXPECT list_f4, list_f4_end
    li    t0, 1 << 7
    csrw  mie, t0
    li    t1, MTIMECMP
    sd    zero, 0(t1)
    csrsi mstatus, 8
    nop
    nop
    csrci mstatus, 8
    DONE  __LINE__
    la    t1, vec7_hits
    ld    t0, 0(t1)
    li    a0, __LINE__
    li    t2, 1
    bne   t0, t2, fail
    la    t0, trap
    csrw  mtvec, t0
    # in U, interrupts are taken even with mstatus.MIE = 0
    EXPECT list_f5, list_f5_end
    li    t0, 1 << 7
    csrw  mie, t0
    li    t1, MTIME
    ld    t2, 0(t1)
    addi  t2, t2, 200
    li    t1, MTIMECMP
    sd    t2, 0(t1)
    la    t1, irq_flag                   # earlier timer interrupts set it
    sd    zero, 0(t1)
    li    t0, 0x80
    csrc  mstatus, t0                    # MPIE = 0, so MRET leaves MIE = 0 in U
    TO_U  u_wait_irq
f5_done:
    DONE  __LINE__
    csrw  mie, zero

    # ================= G: a locked entry binds M =================
    NAPOT_ADDR t0, 0x80103000, 0x1000
    csrw  pmpaddr3, t0
    li    t0, (0x10 | 1) | ((NAPOT | 1) << 8) | ((NAPOT | 7) << 16) | ((0x80 | NAPOT) << 24)
    csrw  pmpcfg0, t0
    EXPECT list_g1, list_g1_end
    li    a1, 0x80103000
    ld    a2, 0(a1)                      # fault in M: the entry is locked
g1_done:
    DONE  __LINE__
    csrr  t1, pmpaddr3
    csrw  pmpaddr3, zero                 # ignored
    csrr  t2, pmpaddr3
    li    a0, __LINE__
    bne   t1, t2, fail
    csrr  t1, pmpcfg0
    li    t0, -1
    csrw  pmpcfg0, t0                    # entry 3 is locked: its byte stays
    csrr  t2, pmpcfg0
    srli  t1, t1, 24
    srli  t2, t2, 24
    li    a0, __LINE__
    bne   t1, t2, fail

pass:
    li    t0, 1
    la    t1, tohost
    sd    t0, 0(t1)
1:  j     1b
fail:
    slli  a0, a0, 1
    ori   a0, a0, 1
    la    t1, tohost
    sd    a0, 0(t1)
1:  j     1b

    # ---------------- trap handler ----------------
    .balign 4
trap:
    csrrw t0, mscratch, t0               # t0 = save area
    sd    t1, 8(t0)
    sd    t2, 16(t0)
    sd    t3, 24(t0)
    sd    a0, 32(t0)
    csrr  t1, mscratch
    sd    t1, 0(t0)                      # the interrupted t0
    csrw  mscratch, t0
    # compare with the next expected trap
    la    t1, exp_ptr
    ld    t2, 0(t1)
    ld    t3, 8(t1)
    li    a0, 9000
    beq   t2, t3, fail                   # no trap expected
    ld    t3, 0(t2)
    csrr  t1, mcause
    li    a0, 9001
    bne   t1, t3, fail
    ld    t3, 8(t2)
    li    t1, -1
    beq   t3, t1, 1f
    csrr  t1, mtval
    li    a0, 9002
    bne   t1, t3, fail
1:  ld    t3, 16(t2)                     # resume point
    addi  t2, t2, 24
    la    t1, exp_ptr
    sd    t2, 0(t1)
    csrr  t1, mcause
    bltz  t1, trap_irq
    beqz  t3, 2f
    # exception with a resume label: continue there in M mode
    csrw  mepc, t3
    li    t1, 0x1800
    csrs  mstatus, t1
    j     trap_ret
2:  # resume 0: skip the faulting instruction, same mode
    csrr  t1, mepc
    lhu   t2, 0(t1)
    andi  t2, t2, 3
    addi  t1, t1, 2
    li    t3, 3
    bne   t2, t3, 3f
    addi  t1, t1, 2
3:  csrw  mepc, t1
    j     trap_ret
trap_irq:
    slli  t1, t1, 1
    srli  t1, t1, 1
    li    t2, 7
    bne   t1, t2, 1f
    li    t2, MTIMECMP
    li    t3, -1
    sd    t3, 0(t2)
    la    t2, irq_flag
    li    t3, 1
    sd    t3, 0(t2)
1:  li    t2, 3
    bne   t1, t2, 1f
    li    t2, MSIP
    sw    zero, 0(t2)
1:  li    t2, 11
    bne   t1, t2, trap_ret
    li    t2, MEIPREG
    sw    zero, 0(t2)
trap_ret:
    csrr  t0, mscratch
    ld    t1, 8(t0)
    ld    t2, 16(t0)
    ld    t3, 24(t0)
    ld    a0, 32(t0)
    ld    t0, 0(t0)
    mret

    # vectored table: slot 7 (machine timer) counts its hits
    .balign 64
vec_table:
    .option push
    .option norvc
    .rept 7
    j     trap
    .endr
    j     vec7
    .rept 4
    j     trap
    .endr
    .option pop
vec7:
    csrrw t0, mscratch, t0               # t0 = save area
    sd    t1, 40(t0)
    sd    t2, 48(t0)
    la    t1, vec7_hits
    ld    t2, 0(t1)
    addi  t2, t2, 1
    sd    t2, 0(t1)
    ld    t1, 40(t0)
    ld    t2, 48(t0)
    csrrw t0, mscratch, t0               # back as trap expects it
    j     trap

    # ---------------- U-mode code ----------------
u_data:
    li    a1, 0x80100008
    ld    a2, 0(a1)                      # R: allowed
    sd    a2, 0(a1)                      # store to read-only: fault 7
    .balign 4
u_data2:
    li    a1, 0x80101000
    ld    a2, 0(a1)                      # no access: fault 5
u_data3:
    li    a1, 0x80100008
    amoadd.d a2, a3, (a1)                # atomics need R and W: fault 7
u_data4:
    li    a1, 0x80100008
    lr.d  a2, (a1)                       # LR needs R only: allowed
    li    a1, 0x80200000
    ld    a2, 0(a1)                      # no entry matches: denied in U
u_data5:
    li    a1, 0x80100010
    csrr  a2, mstatus                    # M CSR from U: illegal
u_data6:
    mret                                 # MRET from U: illegal
u_data7:
    ecall

u_cbo_off:
    li    a1, 0x80100000
    cbo.clean (a1)                       # menvcfg.CBCFE = 0: illegal
u_cbo_off2:
    cbo.inval (a1)                       # menvcfg.CBIE = 0: illegal
u_cbo_off3:
    ecall

u_cbo_on:
    li    a1, 0x80100080                 # (the line at 0x8010_0000 also overlaps the NA4 entry: denied)
    cbo.clean (a1)                       # read-only line: allowed (R or W)
    cbo.inval (a1)                       # CBIE = 01: allowed
    li    a1, 0x80101040
    cbo.flush (a1)                       # no access: fault 7, mtval = rs1
u_cbo_on2:
    ecall

u_counters_off:
    rdcycle a1                           # mcounteren = 0: illegal
u_counters_off2:
    rdtime a1
u_counters_off3:
    rdinstret a1
u_counters_off4:
    ecall

u_counters_on:
    rdcycle a1
    rdtime a1
    rdinstret a1
    csrr  a1, 0xC03                      # hpmcounter3: mcounteren bit 3 is not implemented
u_counters_on2:
    ecall

u_wfi:
    wfi                                  # TW = 1: illegal in U
u_wfi2:
    ecall

u_wait_irq:
    la    t1, irq_flag
1:  ld    t0, 0(t1)
    beqz  t0, 1b
    sd    zero, 0(t1)
    ecall

    # ---------------- code at a fixed address for test A ----------------
    .section .ufetch, "ax"
ufetch:
    .option push
    .option rvc
    .rept 15
    c.nop
    .endr
    .option norvc
    addi  x0, x0, 0                      # bytes 0x1E..0x21: the upper half is not executable
    .option pop

    # ---------------- data ----------------
    .section .tohost, "aw"
    .balign 8
    .globl tohost
tohost:   .dword 0
fromhost: .dword 0

    .data
    .balign 8
exp_ptr:   .dword 0, 0                   # next expected entry, end of list
save:      .dword 0, 0, 0, 0, 0, 0, 0
irq_flag:  .dword 0
vec7_hits: .dword 0

list_a1:  .dword 1, 0x80010020, a1_done
list_a1_end:
list_a2:  .dword 1, 0x80010020, a2_done
list_a2_end:
list_b1:  .dword 5, 0x80100000, b1_done
list_b1_end:
list_b2:  .dword 7, 0x80100008, 0
          .dword 5, 0x80101000, 0
          .dword 7, 0x80100008, 0
          .dword 5, 0x80200000, 0
          .dword 2, -1, 0
          .dword 2, -1, 0
          .dword 8, 0, b2_done
list_b2_end:
list_b3:  .dword 5, 0x80101000, b3_done
list_b3_end:
list_c1:  .dword 2, -1, 0
          .dword 2, -1, 0
          .dword 8, 0, c1_done
list_c1_end:
list_c2:  .dword 7, 0x80101040, 0
          .dword 8, 0, c2_done
list_c2_end:
list_d1:  .dword 2, -1, 0
          .dword 2, -1, 0
          .dword 2, -1, 0
          .dword 8, 0, d1_done
list_d1_end:
list_d2:  .dword 2, -1, 0
          .dword 8, 0, d2_done
list_d2_end:
list_d3:  .dword 3, -1, d3_done
list_d3_end:
list_d4:  .dword 11, 0, d4_done
list_d4_end:
list_e1:  .dword 2, -1, 0
          .dword 8, 0, e1_done
list_e1_end:
list_f1:  .dword IRQ | 7, 0, 0
list_f1_end:
list_f2:  .dword IRQ | 3, 0, 0
          .dword IRQ | 11, 0, 0
list_f2_end:
list_f3:  .dword IRQ | 11, 0, 0
          .dword IRQ | 3, 0, 0
          .dword IRQ | 7, 0, 0
list_f3_end:
list_f4:  .dword IRQ | 7, 0, 0
list_f4_end:
list_f5:  .dword IRQ | 7, 0, 0
          .dword 8, 0, f5_done
list_f5_end:
list_g1:  .dword 5, 0x80103000, g1_done
list_g1_end:
