#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Random program generator for the worker core (run in lockstep with the model).

    gen_worker_random.py SEED N [--lane] > prog.S

With --lane, every worker of a lane runs the program: registers start from
values mixed with mhartid, each worker's data window overlaps its neighbours'
(so workers contend for the same lines, atomics and reservations), and each
worker ends by writing 1 to tohost + 8 * mhartid.

N random instructions: integer and M-extension arithmetic on random and corner
values, loads and stores (some misaligned, which trap and are skipped),
atomics and LR/SC, CSR reads and writes, MIE toggling, FENCE, FENCE.I, cache-
block operations, forward branches and jumps, and ECALLs that switch between M
and U mode. The assembler compresses what it can, so 16- and 32-bit
instructions mix and 32-bit ones straddle word boundaries. The trap handler
skips faulting instructions and returns from interrupts; the program ends by
writing 1 to tohost. Correctness is judged by lockstep comparison, not by the
program itself.
"""
import random
import sys

seed, n = int(sys.argv[1]), int(sys.argv[2])
lane = "--lane" in sys.argv[3:]
R = random.Random(seed)

CORNER = [0, 1, -1, 2, -2, 0x7FFFFFFF, -0x80000000, 0x80000000, 0xFFFFFFFF, 0x7FFFFFFFFFFFFFFF,
          -0x8000000000000000, 0x5555555555555555, -0x5555555555555556]
# registers the program writes: everything except zero, s0 (data base) and the handler's t0-t2
REGS = [r for r in ["ra", "sp"] + ([] if lane else ["gp"]) + ["tp", "s1", "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7",
                    "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "t3", "t4", "t5", "t6"]]
C_REGS = ["s1", "a0", "a1", "a2", "a3", "a4", "a5"]   # x8-x15 without s0: compressible

def reg(compressible_bias=0.5):
    return R.choice(C_REGS) if R.random() < compressible_bias else R.choice(REGS)

def imm(bits):
    return R.randint(-(1 << (bits - 1)), (1 << (bits - 1)) - 1)

out = []
emit = out.append

emit(""".section .text.init
.globl _start
_start:
    la    t0, trap
    csrw  mtvec, t0
    la    t0, save
""" + ("""    csrr  t1, mhartid
    slli  t1, t1, 5
    add   t0, t0, t1                    # a trap save area per worker
""" if lane else "") + """    csrw  mscratch, t0
    li    t0, -1
    csrw  pmpaddr0, t0
    li    t0, 0x1F                      # entry 0: NAPOT over everything, RWX (U may run anywhere)
    csrw  pmpcfg0, t0
    li    t0, 0x50
    csrw  0x30A, t0                     # menvcfg: cache-block operations allowed in U
    csrwi mcounteren, 7
    la    s0, data
""")
if lane:
    emit("""    csrr  t1, mhartid
    andi  t2, t1, 3
    slli  t2, t2, 9
    add   s0, s0, t2                    # data windows 512 bytes apart: they overlap
    slli  t2, t1, 3
    la    gp, tohost
    add   gp, gp, t2                    # this worker's result slot
    li    t2, 0x9E3779B97F4A7C15
    mul   t1, t1, t2                    # mixed into every register below""")
for r in REGS:
    v = R.choice(CORNER) if R.random() < 0.4 else R.getrandbits(64) - (1 << 63)
    emit(f"    li    {r}, {v}")
    if lane and R.random() < 0.7:
        emit(f"    xor   {r}, {r}, t1")
emit(f"    li    t0, {R.choice([0, 0x8, 0x80, 0x800, 0x888])}")
emit("    csrw  mie, t0")
emit("    csrsi mstatus, 8" if R.random() < 0.5 else "    csrci mstatus, 8")

labels = 0
pending = []          # (position, label) for forward branches
for i in range(n):
    # place labels that forward branches target
    for p in [p for p in pending if p[0] == i]:
        emit(f"L{p[1]}:")
    pending = [p for p in pending if p[0] != i]
    k = R.random()
    d, a, b = reg(), reg(), reg()
    if k < 0.30:
        op = R.choice(["add", "sub", "and", "or", "xor", "sll", "srl", "sra", "slt", "sltu",
                       "addw", "subw", "sllw", "srlw", "sraw"])
        if op in ("add", "and", "or", "xor", "sub", "addw", "subw") and R.random() < 0.5:
            a = d
            if op == "add" or R.random() < 0.6:
                a, b = d, R.choice(C_REGS)
        emit(f"    {op} {d}, {a}, {b}")
    elif k < 0.45:
        op = R.choice(["addi", "andi", "ori", "xori", "slti", "sltiu", "addiw", "slli", "srli", "srai",
                       "slliw", "srliw", "sraiw", "lui", "auipc", "li", "mv"])
        if op in ("slli", "srli", "srai"):
            emit(f"    {op} {d}, {R.choice([d, a])}, {R.randint(0, 63)}")
        elif op in ("slliw", "srliw", "sraiw"):
            emit(f"    {op} {d}, {a}, {R.randint(0, 31)}")
        elif op in ("lui", "auipc"):
            emit(f"    {op} {d}, {R.randint(0, 0xFFFFF)}")
        elif op == "li":
            emit(f"    li {d}, {R.choice([imm(6), imm(12), R.choice(CORNER)])}")
        elif op == "mv":
            emit(f"    mv {d}, {a}")
        else:
            emit(f"    {op} {d}, {R.choice([d, a])}, {imm(6) if R.random() < 0.5 else imm(12)}")
    elif k < 0.55:
        op = R.choice(["mul", "mulh", "mulhsu", "mulhu", "mulw", "div", "divu", "rem", "remu",
                       "divw", "divuw", "remw", "remuw"])
        emit(f"    {op} {d}, {a}, {b}")
    elif k < 0.70:
        op, size = R.choice([("lb", 1), ("lh", 2), ("lw", 4), ("ld", 8), ("lbu", 1), ("lhu", 2), ("lwu", 4),
                             ("sb", 1), ("sh", 2), ("sw", 4), ("sd", 8)])
        off = R.randint(0, 255) * size
        if R.random() < 0.08:
            off += R.randint(1, max(1, size - 1))      # misaligned: traps
        if R.random() < 0.3:
            off = R.randint(0, 31) * size              # small offsets: compressible forms
        emit(f"    {op} {d if op[0] == 'l' else a}, {off}(s0)")
    elif k < 0.78:
        w = R.choice(["w", "d"])
        off = R.randint(0, 255) * 8 + (4 if w == "w" and R.random() < 0.5 else 0)
        emit(f"    addi  t1, s0, {off}")
        kind = R.random()
        if kind < 0.6:
            op = R.choice(["amoswap", "amoadd", "amoxor", "amoand", "amoor", "amomin", "amomax", "amominu", "amomaxu"])
            emit(f"    {op}.{w} {d}, {b}, (t1)")
        elif kind < 0.85:
            emit(f"    lr.{w} {d}, (t1)")
            if R.random() < 0.7:
                emit(f"    sc.{w} {a}, {b}, (t1)")
        else:
            emit(f"    sc.{w} {a}, {b}, (t1)")
    elif k < 0.86:
        lab = labels
        labels += 1
        pending.append((i + R.randint(1, 6), lab))
        c = R.random()
        if c < 0.7:
            op = R.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
            if R.random() < 0.3:
                emit(f"    {R.choice(['beqz', 'bnez'])} {R.choice(C_REGS)}, L{lab}")
            else:
                emit(f"    {op} {a}, {b}, L{lab}")
        elif c < 0.85:
            emit(f"    j L{lab}")
        else:
            emit(f"    jal {R.choice(['ra', d])}, L{lab}")
    elif k < 0.93:
        c = R.random()
        if c < 0.3:
            emit(f"    csrrw {d}, mscratch, zero" if False else f"    csrr {d}, {R.choice(['mstatus', 'mie', 'mip', 'mepc', 'mcause', 'mtval', 'misa', 'mhartid', 'instret', 'cycle', 'time', 'minstret', 'mcounteren', 'pmpcfg0', 'pmpaddr0', 'mvendorid', '0xC03', '0xB03'])}")
        elif c < 0.5:
            emit(f"    {R.choice(['csrsi', 'csrci'])} mstatus, 8")
        elif c < 0.65:
            emit(f"    csrw mie, {a}")
        elif c < 0.8:
            emit(f"    csrrw {d}, mepc, {a}")
        else:
            emit(f"    csrrs {d}, mtval, {a}")
    elif k < 0.96:
        c = R.random()
        if c < 0.4:
            emit("    fence")
        elif c < 0.6:
            emit("    fence.i")
        else:
            emit(f"    addi  t1, s0, {R.randint(0, 15) * 128}")
            emit(f"    {R.choice(['cbo.clean', 'cbo.flush'] + ([] if lane else ['cbo.inval']))} (t1)")   # inval drops shared data: tested directed
    else:
        emit("    ecall")                       # switches between M and U mode
for p in pending:
    emit(f"L{p[1]}:")

emit("""    li    t1, 1
""" + ("    sd    t1, 0(gp)\n" if lane else "    la    t2, tohost\n    sd    t1, 0(t2)\n") + """1:  j     1b

    # trap handler: interrupts return; ECALL switches mode; other exceptions skip the instruction
    .balign 4
trap:
    csrrw t0, mscratch, t0
    sd    t1, 8(t0)
    sd    t2, 16(t0)
    csrr  t1, mscratch
    sd    t1, 0(t0)
    csrw  mscratch, t0
    csrr  t1, mcause
    bltz  t1, 9f
    li    t2, 8
    beq   t1, t2, 2f
    li    t2, 11
    beq   t1, t2, 3f
1:  csrr  t1, mepc                      # skip the instruction (2 or 4 bytes)
    lhu   t2, 0(t1)
    andi  t2, t2, 3
    addi  t1, t1, 2
    addi  t2, t2, -3
    bnez  t2, 4f
    addi  t1, t1, 2
4:  csrw  mepc, t1
    j     9f
2:  li    t2, 0x1800                    # ECALL from U: return to M
    csrs  mstatus, t2
    j     1b
3:  li    t2, 0x1800                    # ECALL from M: return to U
    csrc  mstatus, t2
    j     1b
9:  csrr  t0, mscratch
    ld    t1, 8(t0)
    ld    t2, 16(t0)
    ld    t0, 0(t0)
    mret

    .section .tohost, "aw"
    .balign 8
    .globl tohost
tohost: .dword 0
    .rept 16
    .dword 0
    .endr

    .data
    .balign 4096
save: .fill 64, 8, 0
    .balign 128
data:""")
for _ in range(2048 // 8 * 2 + 32):
    emit(f"    .dword {R.getrandbits(64)}")
print("\n".join(out))
