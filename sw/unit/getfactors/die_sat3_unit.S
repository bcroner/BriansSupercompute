# Bare-metal multi-unit getfactors 3SAT controller + worker image (loaded at 0x8000_0000).
# Hart 0 (unit controller) writes the unit's global partition offset into the worker arena
# at 0x8002_0000 + 0x7F0, launches all NL lanes (16*NL RV64IMAC workers) in parallel,
# waits for all doorbells, cleans the lanes, and reports the SAT witness (or 0) to tohost.
    .equ FINISHER, 0x00100000
    .equ LANES,    0x20000000
    .equ ARENA,    0x80020000

    .section .text.init
    .globl _start
_start:
    csrr  a0, mhartid
    bnez  a0, park_ctrl           # Only hart 0 (unit controller) drives the unit test

    # Launch all NL lanes concurrently on the embedded getfactors worker binary at ARENA
    li    s0, 0                   # lane k
    li    s1, NL
1:  slli  t0, s0, 20
    li    t1, LANES
    add   s2, t1, t0              # lane k MMIO base

    li    t0, 4                   # CMD = 4 (invalidate lane cache)
    sd    t0, 0x28(s2)
    fence iorw, iorw
2:  ld    t0, 0x10(s2)            # wait while STATUS[16] busy
    srli  t0, t0, 16
    andi  t0, t0, 1
    bnez  t0, 2b

    li    t0, 0xFFFF
    sd    t0, 0x18(s2)            # clear doorbells
    li    t0, ARENA
    sd    t0, 0x08(s2)            # RESET_PC = ARENA
    fence iorw, iorw
    li    t0, 0xFFFF
    sd    t0, 0x00(s2)            # RUN = 0xFFFF (start all 16 workers)
    fence iorw, iorw

    addi  s0, s0, 1
    blt   s0, s1, 1b

    # Wait for all NL lanes to complete and clean caches back to unit RAM
    li    s0, 0
    li    t4, 0xFFFF
3:  slli  t0, s0, 20
    li    t1, LANES
    add   s2, t1, t0
4:  ld    t0, 0x18(s2)            # poll DOORBELL == 0xFFFF
    bne   t0, t4, 4b

    sd    zero, 0x00(s2)          # RUN = 0 (stop workers)
    fence iorw, iorw
    li    t0, 2                   # CMD = 2 (clean lane cache to RAM)
    sd    t0, 0x28(s2)
    fence iorw, iorw
5:  ld    t0, 0x10(s2)
    srli  t0, t0, 16
    andi  t0, t0, 1
    bnez  t0, 5b

    addi  s0, s0, 1
    blt   s0, s1, 3b

    # Scan results[0 .. 16*NL - 1] at ARENA + 0x11000 for SAT witness (bit 63 set)
    li    t0, ARENA
    li    t1, 0x11000
    add   t0, t0, t1
    li    t2, 0
    slli  t3, s1, 4               # total_workers = 16 * NL
    li    a1, 0                   # witness accumulator
6:  ld    t4, 0(t0)
    bgez  t4, 7f                  # skip if bit 63 == 0 (UNSAT partition)
    slli  a1, t4, 1               # strip bit 63 -> Z
    srli  a1, a1, 1
7:  addi  t0, t0, 8
    addi  t2, t2, 1
    blt   t2, t3, 6b

    # Write witness (or 0xDEAD if none found on this unit) to tohost and exit via finisher
    la    t0, tohost
    bnez  a1, 8f
    li    a1, 0xDEAD
8:  sd    a1, 0(t0)
    fence iorw, iorw
    li    t1, FINISHER
    li    t2, 0x5555
    sw    t2, 0(t1)

park_ctrl:
    wfi
    j     park_ctrl

    .section .tohost, "aw"
    .align 6
    .globl tohost
tohost: .dword 0
