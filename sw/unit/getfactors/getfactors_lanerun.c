// Freestanding Linux user-space runner for bcroner/getfactors across all NL lanes
// of this unit (16 * NL workers), from the unit's own Linux (docs/unit.md).
// Usage: getfactors_lanerun NL [NVARS] [NCLAUSES]
//
// It builds a planted instance in the unit's HBM partition, in the getfactors
// conventions (variables from 2, FALSE_3SAT padding: sat3_solver.h), starts
// every lane on the worker image and checks the witness the workers return.
#include "sat3_arena.h"
#include "sat3_solver.h"

typedef unsigned long u64;
typedef unsigned int  u32;
typedef short         i16;

#ifndef JOB_PA
#define JOB_PA   0x103FC0000UL   /* 256 KB reserved arena at top of HBM */
#endif
#define JOB_SIZE ((ARENA_SIZE + 0xFFFUL) & ~0xFFFUL)
#define LANES_PA 0x20000000UL

enum { RUN = 0x000, RESET_PC = 0x008, STATUS = 0x010, DOORBELL = 0x018, CMD = 0x028, DB_VAL = 0x100 };
enum { SYS_openat = 56, SYS_write = 64, SYS_exit = 93, SYS_mmap = 222, SYS_nanosleep = 101 };

static long sys(long n, long a, long b, long c, long d, long e, long f) {
    register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d,
                  a4 asm("a4") = e, a5 asm("a5") = f, a7 asm("a7") = n;
    asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5), "r"(a7) : "memory");
    return a0;
}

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
static void msleep(long ms) { long ts[2] = {0, ms * 1000000}; sys(SYS_nanosleep, (long)ts, 0, 0, 0, 0, 0); }

extern const unsigned char worker_bin_start[], worker_bin_end[];
asm(".section .rodata\n.balign 8\nworker_bin_start:\n.incbin \"worker_sat3.bin\"\nworker_bin_end:\n.text\n");

void start_c(long* sp) {
    long argc = sp[0];
    char** argv = (char**)(sp + 1);
    u64 nl = (argc > 1) ? num(argv[1]) : 16;
    u32 nvars = (argc > 2) ? (u32)num(argv[2]) : 16;
    u32 nclauses = (argc > 3) ? (u32)num(argv[3]) : 64;
    u64 total_workers = nl * 16;
    u32 chops = 0;
    while ((1UL << chops) < total_workers) chops++;      // one partition per worker
    u32 n = nvars + 2;                                   // variables 2 .. n-1

    long fd = sys(SYS_openat, -100, (long)"/dev/mem", 02 | 04010000, 0, 0, 0);
    if (fd < 0) { out("getfactors_lanerun: open /dev/mem failed\n"); sys(SYS_exit, 1, 0, 0, 0, 0, 0); }

    volatile u64* arena = (volatile u64*)sys(SYS_mmap, 0, JOB_SIZE, 3, 1, fd, JOB_PA);
    if ((long)arena < 0 && (long)arena > -4096) { out("getfactors_lanerun: mmap arena failed\n"); sys(SYS_exit, 1, 0, 0, 0, 0, 0); }

    const u64* src = (const u64*)worker_bin_start;
    u64 bin_words = (u64)(worker_bin_end - worker_bin_start + 7) / 8;
    for (u64 i = 0; i < bin_words; i++) arena[i] = src[i];
    arena[ARENA_BASE_HART / 8] = nl + 1;
    arena[ARENA_BASE_IDX / 8] = 0;                       // one unit: global index = local
    arena[ARENA_ABORT / 8] = 0;

    volatile sat3_header_t* hdr = (volatile sat3_header_t*)((u64)arena + ARENA_HEADER);
    hdr->num_vars = n;
    hdr->num_clauses = nclauses;
    hdr->chops = chops;
    hdr->total_workers = (u32)total_workers;
    hdr->leading_trues = 0;
    hdr->reserved = 0;

    // Plant a witness in the partition of the last worker, so the search has to
    // reach the far end of the space.
    u64 free_bits = nvars - chops;
    u64 secret_z = (((total_workers - 1) << free_bits) | (0xA3ULL & ((1ULL << free_bits) - 1ULL))) << 2;
    volatile sat3_clause_t* clauses = (volatile sat3_clause_t*)((u64)arena + ARENA_CLAUSES);
    for (u32 c = 0; c < nclauses; c++) {
        i16 v0 = (i16)(2 + (c % nvars));
        i16 v1 = (i16)(2 + ((c * 3 + 1) % nvars));
        i16 v2 = (i16)(2 + ((c * 7 + 2) % nvars));
        // the first literal is set true by the planted witness, so every clause is
        clauses[c].lit[0] = ((secret_z >> v0) & 1ULL) ? v0 : (i16)-v0;
        clauses[c].lit[1] = (c & 1) ? v1 : (i16)-v1;
        clauses[c].lit[2] = (c & 2) ? v2 : (i16)-v2;
        clauses[c].pad = 0;
    }

    volatile u64* results = (volatile u64*)((u64)arena + ARENA_RESULTS);
    for (u64 w = 0; w < total_workers; w++) results[w] = 0;
    io_fence();

    // Launch all NL lanes concurrently
    volatile u64* lane_regs[16];
    for (u64 k = 0; k < nl; k++) {
        lane_regs[k] = (volatile u64*)sys(SYS_mmap, 0, 0x1000, 3, 1, fd, (long)(LANES_PA + (k << 20)));
        lane_regs[k][CMD / 8] = 4; // invalidate lane cache
        io_fence();
        while ((lane_regs[k][STATUS / 8] >> 16) & 1) {}
        lane_regs[k][DOORBELL / 8] = 0xFFFF;
    lane_regs[k][RESET_PC / 8] = JOB_PA;
        io_fence();
        lane_regs[k][RUN / 8] = 0xFFFF;
    }
    io_fence();

    // Wait for all lanes' 16 workers to finish their Z partitions
    for (u64 k = 0; k < nl; k++) {
        u64 polls = 0;
        while (lane_regs[k][DOORBELL / 8] != 0xFFFF) {
            if (++polls > 20000) { out("getfactors_lanerun: timeout on lane "); outn(k); out("\n"); sys(SYS_exit, 1, 0, 0, 0, 0, 0); }
            msleep(1);
        }
        lane_regs[k][RUN / 8] = 0;
        io_fence();
        lane_regs[k][CMD / 8] = 2; // clean lane cache back to HBM
        io_fence();
        while ((lane_regs[k][STATUS / 8] >> 16) & 1) {}
        lane_regs[k][DOORBELL / 8] = 0xFFFF;
    }
    io_fence();

    u64 sat_count = 0;
    u64 witness = 0;
    u64 winning_worker = 0;
    for (u64 w = 0; w < total_workers; w++) {
        u64 r = results[w];
        if (r & (1ULL << 63)) {
            sat_count++;
            witness = r & ~(1ULL << 63);
            winning_worker = w;
        }
    }
    int ok = sat_count >= 1 && sat3_satisfies((const sat3_clause_t*)clauses, nclauses, witness);

    out("getfactors_lanerun: workers="); outn(total_workers);
    out(" chops="); outn(chops);
    out(" sat_hits="); outn(sat_count);
    out(" winner=worker_"); outn(winning_worker);
    out(" witness="); outx(witness); out("\n");

    out(ok ? "getfactors_lanerun: the witness satisfies every clause\n"
           : "getfactors_lanerun: NO VALID WITNESS\n");
    sys(SYS_exit, ok ? 0 : 1, 0, 0, 0, 0, 0);
}

asm(".text\n.globl _start\n_start:\n  .option push\n  .option norelax\n  la gp, __global_pointer$\n  .option pop\n"
    "  mv a0, sp\n  andi sp, sp, -16\n  call start_c\n1: j 1b\n");
