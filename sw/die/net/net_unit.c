// The units' network on the die, bare metal (make die-net): the unit's end.
// Loaded by the host at 0x8000_0000. Hart 0, the unit controller, sleeps until
// the die interrupts it (PLIC source 30: the host has written MBOX_TO), then
// takes every frame waiting in the host-to-unit ring, checks it, and sends it
// back with every byte inverted. A frame whose first byte is 0xFF ends the
// run: the unit leaves through its finisher with its counts.
// The lane controllers stay parked.
#include "../die.h"
#define BSCNET_RD(base, off)    rdf((u64)(base) + (off))
#define BSCNET_WR(base, off, v) wrf((u64)(base) + (off), (v))
static inline u64 rdf(u64 a) { __asm__ volatile("fence iorw, iorw"); u64 v = rd(a); __asm__ volatile("fence iorw, iorw"); return v; }
static inline void wrf(u64 a, u64 v) { __asm__ volatile("fence iorw, iorw"); wr(a, v); __asm__ volatile("fence iorw, iorw"); }
#include "../linux/driver/bscnet.h"
#include "net_pattern.h"

#define UREG(o)  (0x7F00000000UL + (o))
#define PLIC(o)  (0x0C000000UL + (o))
#define SRC_DIE  30

static unsigned char frame[BSCNET_MAXLEN + 8];
static volatile u64 irqs, taken, bad, done;
static void* ring;

// the unit's own UART reaches the host as its console
static void say(const char* s) { while (*s) { while (!(*(volatile unsigned char*)(UART_THR + 5) & 0x20)) ; putc_(*s++); } }

__attribute__((interrupt("machine"), aligned(4))) static void on_external(void) {
    const u32 id = *(volatile u32*)PLIC(0x200004);                  // claim
    if (id == SRC_DIE) {
        irqs++;
        (void)rdf(UREG(0x00));                                      // MBOX_IN: the die drops the interrupt
        for (;;) {
            int was_full = 0;
            const long n = bscnet_take(ring, BSCNET_H2U, frame, &was_full);
            if (n == 0) break;
            if (n < 0) { bad++; continue; }
            const u64 seq = frame[1] | ((u64)frame[2] << 8);
            if (frame[0] == 0xFF) { done = 1; continue; }
            if (!net_pattern_ok(frame, (u64)n, seq)) bad++;
            taken++;
            for (long i = 0; i < n; i++) frame[i] = (unsigned char)~frame[i];
            // the host takes as this end puts, so a full ring empties; wait for it
            while (bscnet_put(ring, BSCNET_U2H, frame, (u64)n)) ;
            wrf(UREG(0x08), BSCNET_KICK);                           // MBOX_OUT: the host's event
        }
    }
    *(volatile u32*)PLIC(0x200004) = id;                            // complete
}

int main(u64 hart) {
    if (hart != 0) for (;;) __asm__ volatile("wfi");
    say("unit: up\n");
    const u64 part = rdf(UREG(0x38)), bytes = rdf(UREG(0x48));
    ring = (void*)(0x4000000000UL + part + BSCNET_OFF(bytes));
    while (rdf((u64)ring + BSCNET_R_MAGIC) != BSCNET_MAGIC) ;       // the host brings the link up first
    __asm__ volatile("csrw mtvec, %0" :: "r"((u64)on_external));
    *(volatile u32*)PLIC(4 * SRC_DIE) = 1;                          // priority
    *(volatile u32*)PLIC(0x2000) = 1u << SRC_DIE;                   // enable, hart 0 M mode
    *(volatile u32*)PLIC(0x200000) = 0;                             // threshold
    __asm__ volatile("csrw mie, %0" :: "r"(0x800UL));
    wrf((u64)ring + BSCNET_R_USTATE, 1);
    wrf(UREG(0x08), BSCNET_KICK);                                   // tell the host this end is up
    __asm__ volatile("csrsi mstatus, 8");
    while (!done) __asm__ volatile("wfi");
    __asm__ volatile("csrci mstatus, 8");
    say("unit: net done\n");
    // finisher: (code << 16) | 0x3333, or 0x5555 for 0. code = frames, and bit 15 if any was bad
    const u64 code = (taken & 0x7FFF) | (bad ? 0x8000 : 0) | (irqs ? 0 : 0x4000);
    *(volatile u32*)FINISHER = (u32)((code << 16) | 0x3333);
    for (;;) __asm__ volatile("wfi");
}
