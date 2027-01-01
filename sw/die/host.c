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
#ifndef DIE_LINUX
extern volatile u64 tohost;
#else
#include "linux/driver/bsc_die.h"
static long pcie_fd = -1;
#endif

static void load_all_units(u64 dst, const unsigned char* b, const unsigned char* e) {
#ifdef DIE_LINUX
    struct bsc_load l = {BSC_ALL, 0, dst, (u64)b, (u64)(e - b)};
    if (dl_ioctl(dl_open_bsc(), BSC_IOC_LOAD, &l)) dl_die("host: BSC_IOC_LOAD failed\n");
#else
    wr(BCAST(U_LOAD_ADDR), dst);
    for (const unsigned char* p = b; p < e; p += 8) {
        u64 w = 0;
        for (int i = 0; i < 8 && p + i < e; i++) w |= (u64)p[i] << (8 * i);
        wr(BCAST(U_LOAD_DATA), w);
    }
#endif
}

static void unit_clock(u64 u, u64 div) {        // u: a unit, or -1 for all of them; not gated
#ifdef DIE_LINUX
    struct bsc_clock c = {(u32)u, (u32)div, 0};
    if (dl_ioctl(dl_open_bsc(), BSC_IOC_CLOCK, &c)) dl_die("host: BSC_IOC_CLOCK failed\n");
#else
    if (u == ~0UL) wr(BCAST(U_CLKDIV), div); else wr(UCTL(u, U_CLKDIV), div);
#endif
}

// ---------------- the units' consoles ----------------
#define CON_MAX 8
static char con_buf[256][CON_MAX];
static unsigned char con_n[256];
static void con_put(u64 u, char c) { if (con_n[u] < CON_MAX) con_buf[u][con_n[u]++] = c; }
static void con_send_all(char c) {
#ifdef DIE_LINUX
    struct bsc_putc p = {BSC_ALL, (u32)c};
    if (dl_ioctl(dl_open_bsc(), BSC_IOC_PUTC, &p)) dl_die("host: BSC_IOC_PUTC failed\n");
#else
    wr(BCAST(U_CONSOLE), (u64)c);
#endif
}
static void con_collect(u64 units) {            // everything the units have printed so far
#ifdef DIE_LINUX
    struct bsc_char r[64];
    struct { int fd; short events, revents; } p = {(int)dl_open_bsc(), 1 /* POLLIN */, 0};
    long ts[2] = {0, 0};
    (void)units;
    while (dl_sys(SYS_ppoll, (long)&p, 1, (long)ts, 0, 0, 0) == 1) {
        long n = dl_sys(SYS_read, p.fd, (long)r, sizeof r, 0, 0, 0);
        if (n <= 0) break;
        for (long i = 0; i < n / 2; i++) con_put(r[i].unit, (char)r[i].c);
    }
#else
    for (u64 u = 0; u < units; u++)
        for (u64 v; (v = rd(UCTL(u, U_CONSOLE))) & 0x100; ) con_put(u, (char)v);
#endif
}

// ---------------- interrupts, bare metal ----------------
// Claims with interrupts left disabled in mstatus: mip.MEIP is what the PLIC raises.
#ifndef DIE_LINUX
#define PLIC(o) (0x0C000000UL + (o))
static inline void wr4(u64 a, u32 v) { *(volatile u32*)a = v; __asm__ volatile("fence iorw, iorw"); }
static inline u32  rd4(u64 a) { u32 v = *(volatile u32*)a; __asm__ volatile("fence iorw, iorw"); return v; }
static void irq_setup(void) {
    wr4(PLIC(4 * 2), 1); wr4(PLIC(4 * 3), 1);   // units' events, PCIe link
    wr4(PLIC(0x2000), (1u << 2) | (1u << 3));
}
static u32 irq_claim(void) {                    // 0: none within the time
    u64 mip = 0;
    for (int i = 0; i < 2000 && !(mip & 0x800); i++) __asm__ volatile("csrr %0, mip" : "=r"(mip));
    return (mip & 0x800) ? rd4(PLIC(0x200004)) : 0;
}
static void irq_complete(u32 id) { wr4(PLIC(0x200004), id); }
#endif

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
#ifdef DIE_LINUX
    dl_finish(code);
#else
    tohost = (code << 1) | 1;
    for (;;) __asm__ volatile("wfi");
#endif
}

// The board link to the BriansArch package (spec section 9, rtl/die/pcie_link.sv):
// train it, a mailbox round trip (the endpoint model answers with the word
// plus one), the window into the endpoint's memory, and DMA both ways between
// the endpoint and HBM. Returns the number of problems.
#define PCIE(o) (0x20000000UL + (o))
#define J_PCIE  0x40000UL                  // HBM scratch for the DMA test, 2 x 4 KB
#ifdef DIE_LINUX
static u64 pcie_check(void) {                              // through the driver, /dev/bscpcie
    static u64 a[32];
    u64 bad = 0, v = 0x5c0de, irqs = 0;
    struct bsc_link l;
    pcie_fd = dl_sys(SYS_openat, -100, (long)"/dev/bscpcie", 2, 0, 0, 0);
    if (pcie_fd < 0) { puts_("host: no /dev/bscpcie\n"); return 1; }
    if (dl_ioctl(pcie_fd, BSC_IOC_LINK, &l)) { puts_("host: the link does not train\n"); return 1; }
    puts_("host: link to BriansArch up, gen "); putdec(l.gen); puts_(" x"); putdec(l.lanes); putc_('\n');
    if (dl_ioctl(pcie_fd, BSC_IOC_MBOX, &v)) bad++;        // mailbox
    for (int i = 0; i < 100 && v != 0x5c0df; i++) if (dl_ioctl(pcie_fd, BSC_IOC_MBOXIN, &v)) bad++;
    if (v != 0x5c0df) bad++;
    for (u64 i = 0; i < 8; i++) a[i] = 0xA000 + i * 0x111; // window: 8 doublewords
    if (dl_sys(SYS_pwrite64, pcie_fd, (long)a, 64, 0, 0, 0) != 64) bad++;
    for (u64 i = 0; i < 8; i++) a[i] = 0;
    if (dl_sys(SYS_pread64, pcie_fd, (long)a, 64, 0, 0, 0) != 64) bad++;
    for (u64 i = 0; i < 8; i++) if (a[i] != 0xA000 + i * 0x111) bad++;
    for (u64 i = 0; i < 32; i++) {                         // HBM -> endpoint -> HBM
        wr(HBM_WIN + J_PCIE + 8 * i, 0xD1A0000000000000UL | (i * 0x9E37));
        wr(HBM_WIN + J_PCIE + 0x1000 + 8 * i, 0);
    }
    struct bsc_dma d = {0x100, J_PCIE, 256, 0, 0};
    if (dl_ioctl(pcie_fd, BSC_IOC_DMA, &d)) bad++;
    d.hbm = J_PCIE + 0x1000; d.to_hbm = 1;
    if (dl_ioctl(pcie_fd, BSC_IOC_DMA, &d)) bad++;
    for (u64 i = 0; i < 32; i++)
        if (rd(HBM_WIN + J_PCIE + 0x1000 + 8 * i) != (0xD1A0000000000000UL | (i * 0x9E37))) bad++;
    if (dl_ioctl(pcie_fd, BSC_IOC_PIRQS, &irqs) || irqs != 2) bad++;
    puts_("host: link: mailbox, window, 256 bytes of DMA each way, "); putdec(irqs);
    puts_(" interrupts: "); putdec(bad); puts_(" problems\n");
    return bad;
}
#else
static u64 pcie_check(void) {
    u64 bad = 0;
    wr(PCIE(0x50), 1);                                     // interrupt when a DMA is done
    wr(PCIE(0x00), 1);                                     // link enable
    while (!(rd(PCIE(0x08)) & 1)) ;
    u64 st = rd(PCIE(0x08));
    puts_("host: link to BriansArch up, gen "); putdec((st >> 16) & 0xFF); puts_(" x");
    putdec((st >> 8) & 0xFF); putc_('\n');
    wr(PCIE(0x10), 0x5c0de);                               // mailbox
    for (u64 i = 0; i < 100000 && rd(PCIE(0x18)) != 0x5c0df; i++) ;
    if (rd(PCIE(0x18)) != 0x5c0df) bad++;
    wr(PCIE(0x20), 0);                                     // window: 8 doublewords
    for (u64 i = 0; i < 8; i++) wr(PCIE(0x28), 0xA000 + i * 0x111);
    wr(PCIE(0x20), 0);
    for (u64 i = 0; i < 8; i++) if (rd(PCIE(0x28)) != 0xA000 + i * 0x111) bad++;
    for (u64 i = 0; i < 32; i++) {                         // HBM -> endpoint -> HBM
        wr(HBM_WIN + J_PCIE + 8 * i, 0xD1A0000000000000UL | (i * 0x9E37));
        wr(HBM_WIN + J_PCIE + 0x1000 + 8 * i, 0);
    }
    wr(PCIE(0x30), 0x100); wr(PCIE(0x38), J_PCIE); wr(PCIE(0x40), 256); wr(PCIE(0x48), 2);
    while (!(rd(PCIE(0x08)) & 4)) ;
    if (irq_claim() != 3) bad++;
    wr(PCIE(0x08), 4);
    irq_complete(3);
    if (irq_claim() != 0) bad++;
    wr(PCIE(0x30), 0x100); wr(PCIE(0x38), J_PCIE + 0x1000); wr(PCIE(0x40), 256); wr(PCIE(0x48), 1);
    while (!(rd(PCIE(0x08)) & 4)) ;
    wr(PCIE(0x08), 4);
    for (u64 i = 0; i < 32; i++)
        if (rd(HBM_WIN + J_PCIE + 0x1000 + 8 * i) != (0xD1A0000000000000UL | (i * 0x9E37))) bad++;
    puts_("host: link: mailbox, window, 256 bytes of DMA each way: "); putdec(bad); puts_(" problems\n");
    return bad;
}
#endif

int main(u64 hart) {
#ifndef DIE_LINUX
    if (hart != 0) for (;;) __asm__ volatile("wfi");
#endif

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

    // Every unit comes out of reset with its clock stopped (README 7.3: idle is
    // cheap); start the clocks of all of them, at the reference (CLKDIV 0)
    unit_clock(~0UL, 0);

    // per-unit clocks (spec 5.5): with CLKDIV_ODD set, every second unit runs
    // at reference / (CLKDIV_ODD + 1), so the die runs with its units on
    // different clocks. Written while the units are held in reset.
#ifndef CLKDIV_ODD
#define CLKDIV_ODD 0
#endif
    if (CLKDIV_ODD) {
        for (u64 u = 1; u < units; u += 2) unit_clock(u, CLKDIV_ODD);
        puts_("host: odd units clocked at the reference / "); putdec(CLKDIV_ODD + 1); putc_('\n');
    }

    // the units' HBM partitions (spec 5.3), at their place in the die's HBM map:
    // a token in each, and a two-instruction function its unit answers it with
    u64 pbase = rd(INFO(I_PART_BASE)), pbytes = rd(INFO(I_PART_BYTES));
#define PART(u, o) (HBM_WIN + pbase + (u64)(u) * pbytes + (o))
    for (u64 u = 0; u < units; u++) {
        wr(PART(u, 0), 0xC0DE000000000000UL | u);
        for (u64 o = 8; o < 48; o += 8) wr(PART(u, o), 0);
        wr(PART(u, 0x1000), 0x0000806700150513UL);           // addi a0, a0, 1; ret
    }

    // 3. every unit's RAM, in one pass
    load_all_units(UNIT_RAM, unit_ctrl_bin, unit_ctrl_end);
    load_all_units(ARENA, worker_bin, worker_end);
    puts_("host: unit programs loaded (broadcast)\n");

    // every unit echoes this on its console when it is done
    con_send_all('!');
#ifndef DIE_LINUX
    irq_setup();
    wr(BCAST(U_EVENT_EN), 1);                               // interrupt when a unit exits
#endif

    // 4. go
    for (u64 u = 0; u < units; u++) {
        wr(HBM_WIN + J_RESULTS + 8 * u, 0x5a5a5a5aUL);
        wr(HBM_WIN + J_STOPPED + 8 * u, 0);
    }
    wr(HBM_WIN + J_DONE, 0);
    wr(HBM_WIN + J_GO, 1);

    // 5. results
#ifdef DIE_LINUX
    u64 woken = 0;                                          // asleep until a unit's event
    while (rd(HBM_WIN + J_DONE) != 1) {
        struct bsc_wait ev = {20, 0, 0, 0};
        if (!dl_ioctl(dl_open_bsc(), BSC_IOC_WAIT, &ev)) woken++;
    }
#else
    while (rd(HBM_WIN + J_DONE) != 1) ;
#endif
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
    // each unit that ran answered through its own partition: the token plus one,
    // from the host's function run there; its signature; its result; and it could neither write nor read its
    // neighbour's partition through the shared window
    u64 pbad = 0, pran = 0;
    for (u64 u = 0; u < units; u++) {
        if (rd(HBM_WIN + J_STOPPED + 8 * u)) continue;
        pran++;
        u64 tok = 0xC0DE000000000000UL | u;
        if (rd(PART(u, 0)) != tok || rd(PART(u, 16)) != tok + 1) pbad++;
        if (rd(PART(u, 8)) != rd(HBM_WIN + J_RESULTS + 8 * u)) pbad++;
        if (rd(PART(u, 32)) != 0xC0FFEE00UL + u) pbad++;
        if (rd(PART(u, 24)) != 0) pbad++;                    // what it read of the neighbour's
        if (rd(PART(u, 40)) != 0) pbad++;                    // nobody's write landed here
    }
    puts_("host: partitions: "); putdec(pran); puts_(" units answered through their own, ");
    putdec(pbad); puts_(" problems\n");
    if (pbad) finish(6);
    // the units' consoles, and the interrupts their exits raised
    u64 cbad = 0;
    con_collect(units);
    for (u64 u = 0; u < units; u++) {
        if (rd(HBM_WIN + J_STOPPED + 8 * u)) continue;
        if (con_n[u] != 4 || con_buf[u][0] != 'o' || con_buf[u][1] != 'k' || con_buf[u][2] != '!' || con_buf[u][3] != '\n') cbad++;
    }
#ifdef DIE_LINUX
    u64 irqs = 0;
    dl_ioctl(dl_open_bsc(), BSC_IOC_IRQS, &irqs);
    puts_("host: consoles and events: woken "); putdec(woken); puts_(" times, "); putdec(irqs); puts_(" interrupts, ");
    if (!irqs) cbad++;
#else
    u32 id = irq_claim();
    if (id != 2) cbad++;
    u64 pend = 0, want = 0;
    for (u64 i = 0; i < (units + 63) / 64; i++) pend |= rd(INFO(I_EVENTS + 8 * i));
    for (u64 u = 0; u < units && u < 64; u++)
        if (rd(UCTL(u, U_EVENT)) & 1) want |= 1UL << u;
    if (!pend || pend != want) cbad++;
    wr(BCAST(U_EVENT), 3);                                  // all seen
    irq_complete(id);
    if (irq_claim() != 0 || rd(INFO(I_EVENTS)) != 0) cbad++;
    puts_("host: consoles and events: ");
#endif
    putdec(cbad); puts_(" problems\n");
    if (cbad) finish(8);
    if (!(w >> 63)) { puts_("host: no witness\n"); finish(3); }
    u64 z = w & ~(1UL << 63);
    int ok = satisfies(&h, cl, z);
    puts_("host: witness="); puthex(z); puts_(ok ? " satisfies all clauses\n" : " does NOT satisfy the formula\n");
    if (!ok) finish(4);
    if (bad || reported_sat != nsat) { puts_("host: per-unit results in HBM disagree\n"); finish(5); }
    if (pcie_check()) finish(7);
    puts_("host: DIE-GETFACTORS PASS\n");
    finish(0);
    return 0;
}

#ifdef DIE_LINUX
DL_ENTRY(puts_("host: Linux user space on the host cluster\n"); main(0))
#endif
