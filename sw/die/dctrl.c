// Die controllers (spec 6.1), bare metal. Hart 0 coordinates (the spec's 17th
// controller); harts 1 .. H-1 each run mega-lanes (hart k + 1 runs mega-lane k
// on the full die; with fewer harts they take every (H-1)-th mega-lane).
//
// Coordinator: waits for the host's GO in HBM, starts the mega-lane harts,
// waits for every mega-lane, writes the witness and DONE back to HBM.
// Mega-lane hart: for each unit of its row, gives it its first global worker
// index through its mailbox and releases it from reset; then collects them as
// they finish. As soon as any mega-lane has a witness, every unit still running
// is held in reset: its partitions cannot matter any more (spec 7.4).
#include "die.h"

static volatile u64 start_flag;
static volatile u64 row_done[256];
static volatile u64 row_wit[256];
static volatile u64 row_nsat[256];
static volatile u64 found;             // a witness is in, anywhere on the die

static void run_row(u64 r, u64 row, u64 wpu) {
    u64 b = r * row, w = 0, n = 0;
    for (u64 u = b; u < b + row; u++) {
        wr(UCTL(u, U_MBOX_TO), u * wpu);
        wr(UCTL(u, U_RUN), 1);
    }
    // Collect whichever unit finishes next, not in index order, so that a
    // witness is in hand as early as it can be. Once it is, every unit of the
    // row that has not finished is held in reset: its partitions no longer
    // matter (spec 7.4).
    u64 left = row;
    u64 taken[256];
    for (u64 u = b; u < b + row; u++) taken[u - b] = 0;

    while (left) {
        for (u64 u = b; u < b + row; u++) {
            if (taken[u - b]) continue;
            if (!(rd(UCTL(u, U_STATUS)) & 2)) continue;
            u64 res = rd(UCTL(u, U_MBOX_FROM));
            if (res >> 63) { w = res; n++; found = 1; }
            taken[u - b] = 1;
            left--;
        }
        if (found && left) {
            for (u64 u = b; u < b + row; u++) {
                if (taken[u - b]) continue;
                wr(UCTL(u, U_RUN), 0);
                wr(HBM_WIN + J_STOPPED + 8 * u, 1);
                taken[u - b] = 1;
                left--;
            }
        }
    }
    row_wit[r]  = w;
    row_nsat[r] = n;
    row_done[r] = 1;
}

int main(u64 hart) {
    u64 h = rd(INFO(I_DCTRL)), units = rd(INFO(I_NUM_UNITS)), row = rd(INFO(I_ROW_UNITS));
    u64 rows = units / row, wpu = 16 * rd(INFO(I_LANES));

    if (hart == 0) {
        while (rd(HBM_WIN + J_GO) != 1) ;
        start_flag = 1;
        if (h == 1) for (u64 r = 0; r < rows; r++) run_row(r, row, wpu);
        u64 w = 0, n = 0;
        for (u64 r = 0; r < rows; r++) {
            while (!row_done[r]) ;
            if (row_wit[r] >> 63) w = row_wit[r];
            n += row_nsat[r];
        }
        wr(HBM_WIN + J_WITNESS, w);
        wr(HBM_WIN + J_UNITS_SAT, n);
        wr(HBM_WIN + J_DONE, 1);
    } else {
        while (!start_flag) ;
        for (u64 r = hart - 1; r < rows; r += h - 1) run_row(r, row, wpu);
    }
    for (;;) __asm__ volatile("wfi");
    return 0;
}
