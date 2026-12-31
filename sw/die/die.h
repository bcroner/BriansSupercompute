// BriansSupercompute die address map and job layout (docs/die.md).
#pragma once

typedef unsigned long u64;
typedef unsigned int  u32;
typedef short         i16;

// seen from the host and die-controller clusters
#define HBM_WIN     0x4000000000UL                       // die HBM, straight (no mega-lane cache)
#define UCTL(u, o)  (0x10000000000UL + ((u64)(u) << 32) + (o))
#define BCAST(o)    (0x20000000000UL + (o))
#define INFO(o)     (0x30000000000UL + (o))

// unit control window offsets
#define U_RUN       0x00
#define U_LOAD_ADDR 0x08
#define U_LOAD_DATA 0x10
#define U_MBOX_TO   0x18
#define U_MBOX_FROM 0x20
#define U_STATUS    0x28        // bit 0 running, bit 1 exited
#define U_EXIT_VAL  0x30
#define U_CLKDIV    0x38        // bits 7:0 clock divisor (reference / (d + 1)), bit 8 gate (spec 5.5)

// die information
#define I_NUM_UNITS 0x00
#define I_ROW_UNITS 0x08
#define I_LANES     0x10
#define I_HOST      0x18
#define I_DCTRL     0x20

// job layout in HBM (offsets from the start of HBM; J_ABORT is with the types below)
#define J_INSTANCE  0x00000UL   // sat3_header_t, then the clauses
#define J_GO        0x10000UL   // host -> die controllers: 1 = start
#define J_DONE      0x10008UL   // die controllers -> host: 1 = finished
#define J_WITNESS   0x10010UL   // (1 << 63) | Z, or 0 if no partition was satisfiable
#define J_UNITS_SAT 0x10018UL   // how many units reported a satisfying assignment
#define J_RESULTS   0x20000UL   // u64 per unit, written by the units through their mega-lane cache

// unit RAM layout (see sw/unit/getfactors/worker_sat3.c)
#define UNIT_RAM    0x80000000UL
#define ARENA       0x80020000UL

#define UART_THR    0x10000000UL
#define FINISHER    0x00100000UL

// the instance format and the solver conventions (variables from 2, FALSE_3SAT
// padding) come from the worker's port of the getfactors core
#include "../unit/getfactors/sat3_solver.h"

#define J_ABORT     0x10020UL   // set to 1 by the first unit with a witness; the others stop

static inline u64  rd(u64 a)        { return *(volatile u64*)a; }
static inline void wr(u64 a, u64 v) { *(volatile u64*)a = v; }
static inline u64  hartid(void)     { u64 h; __asm__ volatile("csrr %0, mhartid" : "=r"(h)); return h; }

static inline void putc_(char c) { *(volatile unsigned char*)UART_THR = (unsigned char)c; }
static inline void puts_(const char* s) { while (*s) putc_(*s++); }
static inline void puthex(u64 v) {
    puts_("0x");
    for (int i = 60; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]);
}
static inline void putdec(u64 v) {
    char b[24]; int n = 0;
    do { b[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) putc_(b[--n]);
}
