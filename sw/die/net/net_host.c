// The units' network on the die, bare metal (make die-net): the host's end.
//
// Everything the Linux drivers will rely on, on the die's own RTL and in a
// few hundred thousand cycles: the rings of linux/driver/bscnet.h in the
// unit's HBM partition, reached by the unit through its mega-lane cache and by
// the host through the same cache; the host's kick raising the unit's new
// interrupt; the unit's kick raising the host's unit event.
//
//   1. load the unit's program (net_unit.c) into every unit and start them;
//   2. per unit: write MAGIC, wait for the unit to say its end is up;
//   3. send FRAMES frames to each unit, far more than a ring holds, of every
//      length and alignment, as fast as the rings take them, while taking the
//      echoes (every byte inverted) as they come and checking each one;
//   4. send the last frame; each unit leaves through its finisher with how
//      many frames it took, whether any was wrong, and whether it was ever
//      interrupted; check all three.
#include "../die.h"
#define BSCNET_RD(base, off)    rdf((u64)(base) + (off))
#define BSCNET_WR(base, off, v) wrf((u64)(base) + (off), (v))
static inline u64 rdf(u64 a) { __asm__ volatile("fence iorw, iorw"); u64 v = rd(a); __asm__ volatile("fence iorw, iorw"); return v; }
static inline void wrf(u64 a, u64 v) { __asm__ volatile("fence iorw, iorw"); wr(a, v); __asm__ volatile("fence iorw, iorw"); }
#include "../linux/driver/bscnet.h"
#include "net_pattern.h"

#define FRAMES 48
extern const unsigned char net_unit_bin[], net_unit_end[];
extern volatile u64 tohost;

static unsigned char frame[BSCNET_MAXLEN + 8];
static void fail(u64 step, u64 u) {
    puts_("host: FAIL step "); putdec(step); puts_(" unit "); putdec(u); putc_('\n');
    puts_("host: unit status "); puthex(rdf(UCTL(u, U_STATUS))); puts_(" exit "); puthex(rdf(UCTL(u, U_EXIT_VAL)));
    puts_(" mbox "); puthex(rdf(UCTL(u, U_MBOX_FROM))); puts_(" console: ");
    for (u64 v; (v = rdf(UCTL(u, U_CONSOLE))) & 0x100; ) putc_((char)v);
    putc_('\n');
    tohost = (step << 1) | 1 | 0x100;
    for (;;) ;
}

int main(u64 hart) {
    if (hart != 0) for (;;) __asm__ volatile("wfi");
    const u64 units = rd(INFO(I_NUM_UNITS)), pbase = rd(INFO(I_PART_BASE)), pbytes = rd(INFO(I_PART_BYTES));

    // The clocks first: a unit starts with its clock stopped, and its RAM is
    // loaded on its own clock, so words loaded before this are silently lost.
    wrf(BCAST(U_CLKDIV), 0);
    wrf(BCAST(U_LOAD_ADDR), UNIT_RAM);
    for (const unsigned char* p = net_unit_bin; p < net_unit_end; p += 8) {
        u64 w = 0;
        for (int i = 0; i < 8 && p + i < net_unit_end; i++) w |= (u64)p[i] << (8 * i);
        wrf(BCAST(U_LOAD_DATA), w);
    }
    wrf(BCAST(U_RUN), 1);

    u64 kicks = 0;
    for (u64 u = 0; u < units; u++) {
        void* ring = (void*)(HBM_WIN + pbase + u * pbytes + BSCNET_OFF(pbytes));
        for (u64 o = BSCNET_R_USTATE; o <= BSCNET_R_H2U_CONS; o += 8) wrf((u64)ring + o, 0);
        wrf((u64)ring + BSCNET_R_MAGIC, BSCNET_MAGIC);
        for (u64 i = 0; rdf((u64)ring + BSCNET_R_USTATE) != 1; i++) if (i > 200000) fail(2, u);
        for (u64 i = 0; !(rdf(UCTL(u, U_EVENT)) & 2); i++) if (i > 200000) fail(2, u);   // and its kick
        wrf(UCTL(u, U_EVENT), 2);

        u64 sent = 0, got = 0;
        for (u64 spins = 0; got < FRAMES; spins++) {
            if (spins > 4000000) fail(3, u);
            if (sent < FRAMES) {
                const u64 len = net_len(sent);
                net_fill(frame, len, sent);
                if (bscnet_put(ring, BSCNET_H2U, frame, len) == 0) {
                    sent++;
                    wrf(UCTL(u, U_MBOX_TO), BSCNET_KICK);        // the unit's interrupt
                }
            }
            if (rdf(UCTL(u, U_EVENT)) & 2) {                     // the unit kicked
                kicks++;
                wrf(UCTL(u, U_EVENT), 2);
                if (rdf(UCTL(u, U_MBOX_FROM)) != BSCNET_KICK) fail(4, u);
            }
            for (;;) {
                const long n = bscnet_take(ring, BSCNET_U2H, frame, 0);
                if (n == 0) break;
                if (n < 0) fail(5, u);
                for (long i = 0; i < n; i++) frame[i] = (unsigned char)~frame[i];
                if (!net_pattern_ok(frame, (u64)n, got)) fail(6, u);   // in order, whole, inverted once
                got++;
            }
        }
        // the last frame, and the unit's own account
        frame[0] = 0xFF;
        for (int i = 1; i < 60; i++) frame[i] = 0;
        while (bscnet_put(ring, BSCNET_H2U, frame, 60)) ;
        wrf(UCTL(u, U_MBOX_TO), BSCNET_KICK);
        for (u64 i = 0; !(rdf(UCTL(u, U_STATUS)) & 2); i++) if (i > 400000) fail(7, u);
        const u64 code = rdf(UCTL(u, U_EXIT_VAL));
        if (code != FRAMES) { puts_("host: unit says "); puthex(code); putc_('\n'); fail(8, u); }
        puts_("host: unit "); putdec(u); puts_(": "); putdec(FRAMES);
        puts_(" frames each way, every one checked at both ends; the unit was woken by interrupt\n");
    }
    if (kicks == 0) fail(9, 0);
    // what the units printed reaches the host as their consoles
    for (u64 u = 0; u < units; u++) {
        puts_("host: unit "); putdec(u); puts_(" console: ");
        for (u64 v; (v = rdf(UCTL(u, U_CONSOLE))) & 0x100; ) if ((char)v != '\n') putc_((char)v);
        putc_('\n');
    }
    puts_("DIE-NET PASS\n");
    tohost = 1;
    for (;;) ;
}
