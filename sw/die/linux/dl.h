// The die programs (sw/die/host.c, sw/die/dctrl.c) as Linux user programs on
// the host and die-controller clusters (spec 6.1, 7.5): the same source as the
// bare-metal builds, on the die's drivers (driver/bsc_die.c).
//
// Freestanding: raw system calls, no libc, so each program is the whole of its
// cluster's initramfs (/init). Every physical page the program touches (HBM,
// unit control windows, die information) is mapped from /dev/bsc, uncached,
// the first time it is used. The windows
// are outside the clusters' RAM, so the controllers treat them as devices
// (uncached, one doubleword at a time), and a fence orders each access, as the
// out-of-order controllers need between a device write and a read that
// depends on it (docs/unit.md).
#pragma once

typedef unsigned long u64;

enum { SYS_ioctl = 29, SYS_openat = 56, SYS_close = 57, SYS_read = 63, SYS_write = 64,
       SYS_pread64 = 67, SYS_pwrite64 = 68, SYS_mount = 40, SYS_reboot = 142, SYS_exit = 93, SYS_nanosleep = 101,
       SYS_sched_setaffinity = 122, SYS_getpid = 172, SYS_clone = 220, SYS_mmap = 222,
       SYS_wait4 = 260, SYS_ppoll = 73 };

static inline long dl_sys(long n, long a, long b, long c, long d, long e, long f) {
    register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d,
                  a4 asm("a4") = e, a5 asm("a5") = f, a7 asm("a7") = n;
    asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5), "r"(a7) : "memory");
    return a0;
}

// console output, a line at a time
static char dl_line[256];
static int  dl_n;
static inline void dl_flush(void) { if (dl_n) dl_sys(SYS_write, 1, (long)dl_line, dl_n, 0, 0, 0); dl_n = 0; }
static inline void dl_putc(char c) {
    dl_line[dl_n++] = c;
    if (c == '\n' || dl_n == (int)sizeof dl_line) dl_flush();
}

// physical pages, mapped on first use
#define DL_PAGES 128
static long dl_fd = -1;
static u64  dl_pa[DL_PAGES];
static u64  dl_va[DL_PAGES];
static int  dl_np;

static inline void dl_die(const char* s) {
    while (*s) dl_putc(*s++);
    dl_flush();
    dl_sys(SYS_exit, 1, 0, 0, 0, 0, 0);
}

// /dev/bsc, the driver of driver/bsc_die.c; /dev is mounted on first use
static inline long dl_open_bsc(void) {
    if (dl_fd < 0) {
        dl_sys(SYS_mount, (long)"dev", (long)"/dev", (long)"devtmpfs", 0, 0, 0);
        dl_fd = dl_sys(SYS_openat, -100, (long)"/dev/bsc", 02 /* O_RDWR */, 0, 0, 0);
        if (dl_fd < 0) dl_die("cannot open /dev/bsc\n");
    }
    return dl_fd;
}
static inline long dl_ioctl(long fd, unsigned long cmd, void* arg) { return dl_sys(SYS_ioctl, fd, (long)cmd, (long)arg, 0, 0, 0); }

static inline void dl_die_code(u64 code) {
    const char* m = "failed with code ";
    while (*m) dl_putc(*m++);
    dl_putc((char)('0' + code % 10));
    dl_putc('\n');
}

static inline volatile u64* dl_map(u64 pa) {
    u64 pg = pa & ~0xFFFUL;
    for (int i = 0; i < dl_np; i++)
        if (dl_pa[i] == pg) return (volatile u64*)(dl_va[i] + (pa & 0xFFF));
    if (dl_np == DL_PAGES) dl_die("out of page slots\n");
    long va = dl_sys(SYS_mmap, 0, 0x1000, 3 /* RW */, 1 /* MAP_SHARED */, dl_open_bsc(), (long)pg);
    if (va < 0 && va > -4096) dl_die("cannot map a page of /dev/bsc\n");
    dl_pa[dl_np] = pg;
    dl_va[dl_np] = (u64)va;
    dl_np++;
    return (volatile u64*)(va + (pa & 0xFFF));
}

static inline u64 dl_rd(u64 a) {
    volatile u64* p = dl_map(a);
    asm volatile("fence iorw, iorw" ::: "memory");
    u64 v = *p;
    asm volatile("fence iorw, iorw" ::: "memory");
    return v;
}
static inline void dl_wr(u64 a, u64 v) {
    volatile u64* p = dl_map(a);
    asm volatile("fence iorw, iorw" ::: "memory");
    *p = v;
    asm volatile("fence iorw, iorw" ::: "memory");
}

// The end of the run: power the cluster off (OpenSBI writes its finisher). The
// testbench wants the host's PASS line as well, printed only on success.
static inline void dl_finish(u64 code) {
    if (code) dl_die_code(code);
    dl_flush();
    dl_sys(SYS_ioctl, 1, 0x5409 /* TCSBRK: wait for the console */, 1, 0, 0, 0);
    dl_sys(SYS_reboot, 0xfee1dead, 672274793, 0x4321fedc /* power off */, 0, 0, 0);
    for (;;) { long ts[2] = {1000, 0}; dl_sys(SYS_nanosleep, (long)ts, 0, 0, 0, 0, 0); }
}

// what the compiler may call for struct copies
void* memcpy(void* d, const void* s, unsigned long n);
void* memset(void* d, int c, unsigned long n);

// entry: the kernel starts /init with the stack holding argc, argv
#define DL_ENTRY(body)                                                          \
    void* memcpy(void* d, const void* s, unsigned long n) {                     \
        char* a = d; const char* b = s; while (n--) *a++ = *b++; return d; }    \
    void* memset(void* d, int c, unsigned long n) {                             \
        char* a = d; while (n--) *a++ = (char)c; return d; }                    \
    void dl_start_c(long* sp) { (void)sp; body; dl_finish(0); }                 \
    asm(".text\n.globl _start\n_start:\n.option push\n.option norelax\n"       \
        "  la gp, __global_pointer$\n.option pop\n  mv a0, sp\n"               \
        "  andi sp, sp, -16\n  call dl_start_c\n1: j 1b\n");
