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

// What the mega-lane harts and the coordinator share. Bare metal: statics,
// the harts share RAM. Linux: a shared anonymous mapping, and a process per
// mega-lane, pinned to a die-controller CPU of its own.
struct shared {
    volatile u64 start_flag;
    volatile u64 found;                // a witness is in, anywhere on the die
    volatile u64 row_done[256];
    volatile u64 row_wit[256];
    volatile u64 row_nsat[256];
};
#ifdef DIE_LINUX
static struct shared* sh;
#else
static struct shared sh_ram;
static struct shared* const sh = &sh_ram;
#endif
#define start_flag (sh->start_flag)
#define found      (sh->found)
#define row_done   (sh->row_done)
#define row_wit    (sh->row_wit)
#define row_nsat   (sh->row_nsat)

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

#ifndef DIE_LINUX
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
#endif

#ifdef DIE_LINUX
// Linux on the die controllers: the coordinator is /init; each mega-lane is a
// child process on die-controller CPU 1 + (r mod (CPUs - 1)), as the bare-metal
// hart k + 1 runs mega-lane k.
static void linux_main(void) {
    long p = dl_sys(SYS_mmap, 0, sizeof(struct shared), 3, 0x21 /* MAP_SHARED | MAP_ANONYMOUS */, -1, 0);
    if (p < 0 && p > -4096) dl_die("dctrl: cannot map shared memory\n");
    sh = (struct shared*)p;
    u64 h = rd(INFO(I_DCTRL)), units = rd(INFO(I_NUM_UNITS)), row = rd(INFO(I_ROW_UNITS));
    u64 rows = units / row, wpu = 16 * rd(INFO(I_LANES));
    puts_("dctrl: Linux user space on the die controllers, "); putdec(rows); puts_(" mega-lanes\n");
    while (rd(HBM_WIN + J_GO) != 1) ;
    for (u64 r = 0; r < rows; r++) {
        long pid = dl_sys(SYS_clone, 17 /* SIGCHLD */, 0, 0, 0, 0, 0);
        if (pid == 0) {
            u64 mask = (h > 1) ? (1UL << (1 + r % (h - 1))) : 1UL;
            dl_sys(SYS_sched_setaffinity, 0, sizeof mask, (long)&mask, 0, 0, 0);
            run_row(r, row, wpu);
            dl_flush();
            dl_sys(SYS_exit, 0, 0, 0, 0, 0, 0);
        }
        if (pid < 0) dl_die("dctrl: fork failed\n");
    }
    u64 w = 0, n = 0;
    for (u64 r = 0; r < rows; r++) {
        while (!row_done[r]) ;
        if (row_wit[r] >> 63) w = row_wit[r];
        n += row_nsat[r];
    }
    for (u64 r = 0; r < rows; r++) dl_sys(SYS_wait4, -1, 0, 0, 0, 0, 0);
    wr(HBM_WIN + J_WITNESS, w);
    wr(HBM_WIN + J_UNITS_SAT, n);
    wr(HBM_WIN + J_DONE, 1);
    puts_("dctrl: done, witness "); puthex(w); putc_('\n');
    dl_flush();
    for (;;) { long ts[2] = {1000, 0}; dl_sys(SYS_nanosleep, (long)ts, 0, 0, 0, 0, 0); }
}
DL_ENTRY(linux_main())
#endif
