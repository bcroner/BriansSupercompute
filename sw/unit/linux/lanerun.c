// lanerun: run a job on lanes of this unit from Linux user space and check it.
//
//   lanerun NL LANE [LANE ...]
//
// NL is the number of lanes in the unit (worker hart ids start at NL + 1).
// For each LANE given: invalidate the lane's cache, start its 16 workers on
// the job, wait for all 16 doorbells, stop the workers, clean the lane's cache
// to RAM, then check every worker's result and doorbell value. Several
// lanerun processes may drive different lanes at the same time (they share
// the job image; each writes only its own lanes' result words).
//
// Freestanding (raw Linux system calls, no libc), so it is a few KB in the
// unit's 8 MB.
typedef unsigned long u64;
typedef unsigned int u32;
#ifndef JOB_PA
#define JOB_PA   0x103FF0000UL     /* top 64 KB of a 64 MB HBM partition (build.sh sets it) */
#endif
#define JOB_SIZE 0x10000UL
#define LANES_PA 0x20000000UL

void start_c(long* sp);
static long sys(long n, long a, long b, long c, long d, long e, long f) {
    register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d,
                  a4 asm("a4") = e, a5 asm("a5") = f, a7 asm("a7") = n;
    asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5), "r"(a7) : "memory");
    return a0;
}
enum { SYS_openat = 56, SYS_write = 64, SYS_exit = 93, SYS_mmap = 222, SYS_nanosleep = 101 };

static void out(const char* s) { long n = 0; while (s[n]) n++; sys(SYS_write, 1, (long)s, n, 0, 0, 0); }
static void outn(u64 v) {
    char b[24]; int i = 23; b[i] = 0;
    do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
    out(b + i);
}
static void outx(u64 v) {
    char b[19]; b[18] = 0;
    for (int i = 17; i >= 2; i--) { b[i] = "0123456789abcdef"[v & 15]; v >>= 4; }
    b[0] = '0'; b[1] = 'x';
    out(b);
}
static u64 num(const char* s) { u64 v = 0; while (*s >= '0' && *s <= '9') v = v * 10 + (u64)(*s++ - '0'); return v; }
static void io_fence() { asm volatile("fence iorw, iorw" ::: "memory"); }
static void fail(const char* why, u64 lane, u64 w, u64 got, u64 want) {
    out("lanerun: lane "); outn(lane); out(" worker "); outn(w); out(": "); out(why);
    out(" "); outx(got); out(", want "); outx(want); out("\n");
    sys(SYS_exit, 1, 0, 0, 0, 0, 0);
}
static void msleep(long ms) { long ts[2] = {0, ms * 1000000}; sys(SYS_nanosleep, (long)ts, 0, 0, 0, 0, 0); }

extern const unsigned char job_start[], job_end[];
asm(".section .rodata\n.balign 8\njob_start:\n.incbin \"job.bin\"\njob_end:\n.text\n");

static u64 f(u64 id) {
    u64 a = 0;
    for (u64 i = 0; i < 300; i++) a += (i * id) ^ (i >> 1);
    return a;
}

enum { RUN = 0x000, RESET_PC = 0x008, STATUS = 0x010, DOORBELL = 0x018, CMD = 0x028, DB_VAL = 0x100 };

void start_c(long* sp) {
    long argc = sp[0];
    char** argv = (char**)(sp + 1);
    if (argc < 3) { out("usage: lanerun NL LANE [LANE ...]\n"); sys(SYS_exit, 2, 0, 0, 0, 0, 0); }
    u64 nl = num(argv[1]);
    long fd = sys(SYS_openat, -100, (long)"/dev/mem", 02 | 04010000 /* O_RDWR | O_SYNC */, 0, 0, 0);
    if (fd < 0) { out("lanerun: cannot open /dev/mem\n"); sys(SYS_exit, 1, 0, 0, 0, 0, 0); }
    volatile u64* job = (volatile u64*)sys(SYS_mmap, 0, JOB_SIZE, 3, 1 /* MAP_SHARED */, fd, JOB_PA);
    if ((long)job < 0 && (long)job > -4096) { out("lanerun: cannot map the job region\n"); sys(SYS_exit, 1, 0, 0, 0, 0, 0); }
    // the job image (the same bytes from every lanerun) and the base hart id
    const u64* src = (const u64*)job_start;
    for (u64 i = 0; i < (u64)(job_end - job_start + 7) / 8; i++) job[i] = src[i];
    job[0x7F8 / 8] = nl + 1;
    io_fence();

    for (long a = 2; a < argc; a++) {
        u64 k = num(argv[a]);
        volatile u64* r = (volatile u64*)sys(SYS_mmap, 0, 0x1000, 3, 1, fd, (long)(LANES_PA + (k << 20)));
        if ((long)r < 0 && (long)r > -4096) { out("lanerun: cannot map lane registers\n"); sys(SYS_exit, 1, 0, 0, 0, 0, 0); }
        volatile u64* res = job + 0x1000 / 8 + 16 * k;
        for (int w = 0; w < 16; w++) res[w] = 0;
        io_fence();
        r[CMD / 8] = 4;                           // invalidate: drop any old copy of the job and results
        io_fence();
        while ((r[STATUS / 8] >> 16) & 1) {}
        r[DOORBELL / 8] = 0xFFFF;                 // clear old doorbells
        r[RESET_PC / 8] = JOB_PA;
        io_fence();
        r[RUN / 8] = 0xFFFF;
        io_fence();
        u64 polls = 0;
        while (r[DOORBELL / 8] != 0xFFFF) {
            if (++polls > 2000) fail("doorbells pending", k, 16, r[DOORBELL / 8], 0xFFFF);
            msleep(1);
        }
        r[RUN / 8] = 0;
        io_fence();
        r[CMD / 8] = 2;                           // clean: results to RAM
        io_fence();
        while ((r[STATUS / 8] >> 16) & 1) {}
        io_fence();
        for (u64 w = 0; w < 16; w++) {
            u64 id = nl + 1 + 16 * k + w;
            if (res[w] != f(id)) fail("result", k, w, res[w], f(id));
            if (r[DB_VAL / 8 + w] != id) fail("doorbell value", k, w, r[DB_VAL / 8 + w], id);
        }
        r[DOORBELL / 8] = 0xFFFF;
        io_fence();
        if (r[DOORBELL / 8] != 0) fail("doorbell clear", k, 16, r[DOORBELL / 8], 0);
        out("lanerun: lane "); outn(k); out(": 16 workers ran the job, all results correct ("); outn(polls); out(" polls)\n");
    }
    sys(SYS_exit, 0, 0, 0, 0, 0, 0);
}

asm(".text\n.globl _start\n_start:\n  .option push\n  .option norelax\n  la gp, __global_pointer$\n  .option pop\n"
    "  mv a0, sp\n  andi sp, sp, -16\n  call start_c\n1: j 1b\n");
