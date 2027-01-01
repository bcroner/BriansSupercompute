// SPDX-License-Identifier: AGPL-3.0-or-later
// pcietest: exercise the host's board-link driver (/dev/briansarch) end to end.
//
//   1. link status (generation, lanes)
//   2. mailbox round trips with the endpoint
//   3. write a pattern into endpoint memory through the window, read it back
//   4. DMA it endpoint -> die HBM; check HBM through /dev/mem
//   5. change it in HBM, DMA HBM -> endpoint elsewhere; read it back through the window
//   6. the driver's argument checks (unaligned access, bad DMA)
// Prints PCIE-TEST PASS or the first thing that differed. Freestanding (raw
// system calls), like the unit's lanerun.
#include "briansarch_pcie.h"
typedef unsigned long u64;

static long sys(long n, long a, long b, long c, long d, long e, long f) {
    register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d,
                  a4 asm("a4") = e, a5 asm("a5") = f, a7 asm("a7") = n;
    asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5), "r"(a7) : "memory");
    return a0;
}
enum { SYS_ioctl = 29, SYS_openat = 56, SYS_lseek = 62, SYS_read = 63, SYS_write = 64, SYS_exit = 93,
       SYS_mmap = 222 };
#define HBM_PA 0x4000000000UL
#define N 32                                   /* doublewords per transfer */

static void out(const char* s) { long n = 0; while (s[n]) n++; sys(SYS_write, 1, (long)s, n, 0, 0, 0); }
static void outx(u64 v) {
    char b[19]; b[18] = 0;
    for (int i = 17; i >= 2; i--) { b[i] = "0123456789abcdef"[v & 15]; v >>= 4; }
    b[0] = '0'; b[1] = 'x'; out(b);
}
static void outn(u64 v) {
    char b[24]; int i = 23; b[i] = 0;
    do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
    out(b + i);
}
static void fail(const char* what, u64 got, u64 want) {
    out("pcietest: "); out(what); out(": "); outx(got); out(", want "); outx(want); out("\nPCIE-TEST FAIL\n");
    sys(SYS_exit, 1, 0, 0, 0, 0, 0);
}
static u64 pat(u64 i, u64 salt) { return (i * 0x9E3779B97F4A7C15UL) ^ salt; }

void start_c(void) {
    long fd = sys(SYS_openat, -100, (long)"/dev/briansarch", 2, 0, 0, 0);
    if (fd < 0) fail("open /dev/briansarch", (u64)fd, 0);
    long mfd = sys(SYS_openat, -100, (long)"/dev/mem", 02 | 04010000, 0, 0, 0);
    if (mfd < 0) fail("open /dev/mem", (u64)mfd, 0);
    volatile u64* hbm = (volatile u64*)sys(SYS_mmap, 0, 0x10000, 3, 1, mfd, (long)HBM_PA);
    if ((long)hbm < 0 && (long)hbm > -4096) fail("map die HBM", (u64)hbm, 0);

    struct briansarch_status st;
    if (sys(SYS_ioctl, fd, BRIANSARCH_IOC_STATUS, (long)&st, 0, 0, 0)) fail("status ioctl", 1, 0);
    if (!st.link_up) fail("link up", st.link_up, 1);
    out("pcietest: link up, gen "); outn(st.gen); out(" x"); outn(st.lanes); out("\n");

    for (u64 k = 1; k <= 3; k++) {
        struct briansarch_mbox m = { .out = 0x1000 * k + 7, .in = 0 };
        if (sys(SYS_ioctl, fd, BRIANSARCH_IOC_MBOX, (long)&m, 0, 0, 0)) fail("mailbox ioctl", k, 0);
        if (m.in != m.out + 1) fail("mailbox answer", m.in, m.out + 1);
    }
    out("pcietest: 3 mailbox round trips\n");

    u64 buf[N], back[N];
    for (u64 i = 0; i < N; i++) buf[i] = pat(i, 0xA5);
    sys(SYS_lseek, fd, 0x100, 0, 0, 0, 0);
    if (sys(SYS_write, fd, (long)buf, sizeof buf, 0, 0, 0) != (long)sizeof buf) fail("window write", 0, sizeof buf);
    sys(SYS_lseek, fd, 0x100, 0, 0, 0, 0);
    if (sys(SYS_read, fd, (long)back, sizeof back, 0, 0, 0) != (long)sizeof back) fail("window read", 0, sizeof back);
    for (u64 i = 0; i < N; i++) if (back[i] != buf[i]) fail("window read back", back[i], buf[i]);
    out("pcietest: 256 bytes written to the endpoint and read back through the window\n");

    struct briansarch_dma d = { .ep = 0x100, .hbm = 0x1000, .len = sizeof buf, .dir = BRIANSARCH_DMA_TO_HBM };
    if (sys(SYS_ioctl, fd, BRIANSARCH_IOC_DMA, (long)&d, 0, 0, 0)) fail("DMA to HBM", 1, 0);
    for (u64 i = 0; i < N; i++) if (hbm[0x1000 / 8 + i] != buf[i]) fail("HBM after DMA", hbm[0x1000 / 8 + i], buf[i]);
    out("pcietest: DMA endpoint -> HBM, 256 bytes, checked in HBM\n");

    for (u64 i = 0; i < N; i++) hbm[0x2000 / 8 + i] = pat(i, 0x5A);
    struct briansarch_dma d2 = { .ep = 0x800, .hbm = 0x2000, .len = sizeof buf, .dir = BRIANSARCH_DMA_FROM_HBM };
    if (sys(SYS_ioctl, fd, BRIANSARCH_IOC_DMA, (long)&d2, 0, 0, 0)) fail("DMA from HBM", 1, 0);
    sys(SYS_lseek, fd, 0x800, 0, 0, 0, 0);
    if (sys(SYS_read, fd, (long)back, sizeof back, 0, 0, 0) != (long)sizeof back) fail("window read 2", 0, sizeof back);
    for (u64 i = 0; i < N; i++) if (back[i] != pat(i, 0x5A)) fail("endpoint after DMA", back[i], pat(i, 0x5A));
    out("pcietest: DMA HBM -> endpoint, 256 bytes, read back through the window\n");

    sys(SYS_lseek, fd, 0x104, 0, 0, 0, 0);
    if (sys(SYS_read, fd, (long)back, 8, 0, 0, 0) != -22) fail("unaligned read refused", 0, -22);
    struct briansarch_dma bad = { .ep = 0, .hbm = 0, .len = 12, .dir = BRIANSARCH_DMA_TO_HBM };
    if (sys(SYS_ioctl, fd, BRIANSARCH_IOC_DMA, (long)&bad, 0, 0, 0) != -22) fail("bad DMA refused", 0, -22);
    out("pcietest: unaligned access and a bad DMA length are refused\nPCIE-TEST PASS\n");
    sys(SYS_exit, 0, 0, 0, 0, 0, 0);
}

asm(".text\n.globl _start\n_start:\n  .option push\n  .option norelax\n  la gp, __global_pointer$\n  .option pop\n"
    "  andi sp, sp, -16\n  call start_c\n1: j 1b\n");
