// Host (BriansRISCV host cluster, hart 0), bare metal: runs one getfactors 3SAT
// job across the whole die (spec 7.4, 7.5).
//
//   1. Reads the die's shape from the information block.
//   2. Writes the instance (header + clauses) into HBM, with the partition
//      count (chops) for this die's number of workers.
//   3. Loads every unit's RAM at once through the broadcast window: the unit
//      controller program at 0x8000_0000, the worker program at 0x8002_0000.
//   4. Clears the result slots and sets GO for the die controllers, which
//      hand out partitions to the units of their mega-lanes and gather results.
//   5. Waits for DONE, checks the witness against the formula itself, checks
//      the per-unit results the units wrote back through their mega-lane
//      caches, prints a report and stops the simulation through tohost.
#include "die.h"

extern const unsigned char unit_ctrl_bin[], unit_ctrl_end[];
extern const unsigned char worker_bin[], worker_end[];
extern const unsigned char instance_bin[], instance_end[];
extern volatile u64 tohost;

static void load_all_units(u64 dst, const unsigned char* b, const unsigned char* e) {
    wr(BCAST(U_LOAD_ADDR), dst);
    for (const unsigned char* p = b; p < e; p += 8) {
        u64 w = 0;
        for (int i = 0; i < 8 && p + i < e; i++) w |= (u64)p[i] << (8 * i);
        wr(BCAST(U_LOAD_DATA), w);
    }
}

static int satisfies(const sat3_header_t* h, const sat3_clause_t* c, u64 z) {
    for (u32 k = 0; k < h->num_clauses; k++) {
        int ok = 0;
        for (int j = 0; j < 3; j++) {
            int l = c[k].lit[j];
            u32 v = (u32)(l > 0 ? l - 1 : -l - 1);
            int b = (int)((z >> v) & 1);
            if ((l > 0 && b) || (l < 0 && !b)) ok = 1;
        }
        if (!ok) return 0;
    }
    return 1;
}

static void finish(u64 code) {            // 0 = pass
    tohost = (code << 1) | 1;
    for (;;) __asm__ volatile("wfi");
}

int main(u64 hart) {
    if (hart != 0) for (;;) __asm__ volatile("wfi");

    u64 units = rd(INFO(I_NUM_UNITS)), row = rd(INFO(I_ROW_UNITS)), lanes = rd(INFO(I_LANES));
    u64 dctrl = rd(INFO(I_DCTRL));
    u64 wpu = 16 * lanes, total = units * wpu;
    u32 chops = 0;
    while ((1UL << chops) < total) chops++;

    puts_("host: die of "); putdec(units); puts_(" units ("); putdec(units / row); puts_(" mega-lanes of ");
    putdec(row); puts_("), "); putdec(total); puts_(" workers, "); putdec(dctrl); puts_(" die controllers\n");

    // 2. the instance, into HBM
    sat3_header_t h;
    const u64* src = (const u64*)instance_bin;          // the blob is 8-byte aligned
    u64* dst = (u64*)&h;
    for (u64 i = 0; i < sizeof h / 8; i++) dst[i] = src[i];
    const sat3_clause_t* cl = (const sat3_clause_t*)(instance_bin + sizeof(sat3_header_t));
    if (chops > h.num_vars) finish(2);
    h.chops = chops;
    h.total_workers = (u32)total;
    const u64* hw = (const u64*)&h;
    for (u64 i = 0; i < sizeof h / 8; i++) wr(HBM_WIN + J_INSTANCE + 8 * i, hw[i]);
    const u64* cw = src + sizeof h / 8;
    for (u64 i = 0; i < h.num_clauses; i++) wr(HBM_WIN + J_INSTANCE + sizeof h + 8 * i, cw[i]);
    puts_("host: instance in HBM: "); putdec(h.num_vars); puts_(" variables, "); putdec(h.num_clauses);
    puts_(" clauses, 2^"); putdec(chops); puts_(" partitions\n");

    // per-unit clocks (spec 5.5): with CLKDIV_ODD set, every second unit runs at
    // reference / (CLKDIV_ODD + 1), so the die runs with its units on different
    // clocks. Written while the units are still held in reset.
#ifndef CLKDIV_ODD
#define CLKDIV_ODD 0
#endif
    if (CLKDIV_ODD) {
        for (u64 u = 1; u < units; u += 2) wr(UCTL(u, U_CLKDIV), CLKDIV_ODD);
        puts_("host: odd units clocked at the reference / "); putdec(CLKDIV_ODD + 1); putc_('\n');
    }

    // 3. every unit's RAM, in one pass
    load_all_units(UNIT_RAM, unit_ctrl_bin, unit_ctrl_end);
    load_all_units(ARENA, worker_bin, worker_end);
    puts_("host: unit programs loaded (broadcast)\n");

    // 4. go
    for (u64 u = 0; u < units; u++) {
        wr(HBM_WIN + J_RESULTS + 8 * u, 0x5a5a5a5aUL);
        wr(HBM_WIN + J_STOPPED + 8 * u, 0);
    }
    wr(HBM_WIN + J_DONE, 0);
    wr(HBM_WIN + J_GO, 1);

    // 5. results
    while (rd(HBM_WIN + J_DONE) != 1) ;
    u64 w = rd(HBM_WIN + J_WITNESS), nsat = rd(HBM_WIN + J_UNITS_SAT);
    u64 bad = 0, reported_sat = 0, stopped = 0;
    for (u64 u = 0; u < units; u++) {
        if (rd(HBM_WIN + J_STOPPED + 8 * u)) {           // held in reset once the witness was in
            stopped++;
            continue;
        }
        u64 r = rd(HBM_WIN + J_RESULTS + 8 * u);        // written back by unit u through its mega-lane cache
        if (r == 0x5a5a5a5aUL) bad++;                    // never arrived in HBM
        else if (r >> 63) { reported_sat++; if (!satisfies(&h, cl, r & ~(1UL << 63))) bad++; }
        if (!(rd(UCTL(u, U_STATUS)) & 2)) bad++;         // unit did not finish
        if (rd(UCTL(u, U_EXIT_VAL)) != 0) {              // its controllers disagreed on the instance
            puts_("host: unit "); putdec(u); puts_(" failed, code "); putdec(rd(UCTL(u, U_EXIT_VAL))); putc_('\n');
            bad++;
        }
    }
    // every unit's own HBM partition (spec 5.3): each wrote its signature there
    // through its mega-lane cache and flushed it out, so the host sees it in HBM
    // at that unit's partition and nowhere else
    u64 pbase = rd(INFO(I_HBM_PART)), psize = rd(INFO(I_HBM_PSZ)), parts = 0;
    for (u64 u = 0; u < units; u++) {
        // a unit held in reset once the witness was in never got that far
        if (rd(HBM_WIN + J_STOPPED + 8 * u)) continue;
        u64 want = 0xC0FFEE00UL + u, got = rd(HBM_WIN + pbase + u * psize);
        if (got != want) {
            puts_("host: unit "); putdec(u); puts_(" partition holds "); puthex(got);
            puts_(" not "); puthex(want); putc_('\n');
            bad++;
        } else {
            parts++;
        }
    }
    puts_("host: "); putdec(parts); puts_(" HBM partitions of ");
    putdec(psize >> 20); puts_(" MB each from "); puthex(pbase); puts_(" carry their own unit's signature\n");

    puts_("host: "); putdec(reported_sat); puts_(" of "); putdec(units); puts_(" units found a satisfying assignment");
    if (stopped) { puts_(", "); putdec(stopped); puts_(" held in reset once the witness was in"); }
    putc_('\n');

    // what the stop flag did inside the units that ran (spec 7.4)
    u64 flagged = 0, gave_up = 0;
    for (u64 u = 0; u < units; u++) {
        if (rd(HBM_WIN + J_STOPPED + 8 * u)) continue;
        if (rd(HBM_WIN + J_DIAG + 16 * u)) flagged++;
        gave_up += rd(HBM_WIN + J_DIAG + 16 * u + 8);
    }
    puts_("host: stop flags raised "); putdec(flagged); puts_(", workers that gave their partition up ");
    putdec(gave_up); putc_('\n');
    for (u64 u = 0; u < units; u++) {
        u64 at = rd(HBM_WIN + J_DIAG + 16 * u);
        if (rd(HBM_WIN + J_STOPPED + 8 * u) || !at) continue;
        puts_("host:   unit "); putdec(u); puts_(": stop flag at its cycle "); putdec(at);
        puts_(", "); putdec(rd(HBM_WIN + J_DIAG + 16 * u + 8)); puts_(" of its workers gave up\n");
    }
    if (!(w >> 63)) { puts_("host: no witness\n"); finish(3); }
    u64 z = w & ~(1UL << 63);
    int ok = satisfies(&h, cl, z);
    puts_("host: witness="); puthex(z); puts_(ok ? " satisfies all clauses\n" : " does NOT satisfy the formula\n");
    if (!ok) finish(4);
    if (bad || reported_sat != nsat) { puts_("host: per-unit results in HBM disagree\n"); finish(5); }
    puts_("host: DIE-GETFACTORS PASS\n");
    finish(0);
    return 0;
}
