// The getfactors 3SAT worker: one partition of the search space Z per worker,
// solved with the port of the getfactors solver core in sat3_solver.h
// (README section 7.4). Freestanding RV64IMAC: no FPU, no libc, no heap.
//
// The arena (sat3_arena.h) holds the header, the clauses, one result and one
// scratch line per worker and the abort flag; the clauses are read-only and
// shared by every worker of the unit.
//
// Early stop (README 7.4): the first worker to find a witness sets the abort
// flag; every worker polls it. Lanes are not coherent with each other (README
// 4.4), so the writer cleans that line and a reader flushes its own copy
// before each poll.
#include "sat3_arena.h"
#include "sat3_solver.h"

typedef sat3_u64 u64;

static inline void cbo_flush(u64 a) { __asm__ volatile("cbo.flush (%0)" :: "r"(a) : "memory"); }
static inline void cbo_clean(u64 a) { __asm__ volatile("cbo.clean (%0)" :: "r"(a) : "memory"); }

/* Drop this lane's copy of the abort line, so the next read of it refills from
   unit RAM. A flush, not an invalidate: if this lane is the one that set the
   flag, its line is still dirty. */
static void abort_poll(const volatile sat3_u64 *flag) { cbo_flush((u64)flag); }

u64 getfactors_worker_main(u64 worker_idx, u64 arena_base)
{
    const sat3_header_t *hdr = (const sat3_header_t *)(arena_base + ARENA_HEADER);
    const sat3_clause_t *cl  = (const sat3_clause_t *)(arena_base + ARENA_CLAUSES);
    volatile u64 *abort_flag = (volatile u64 *)(arena_base + ARENA_ABORT);

    sat3_u32 chops = hdr->chops;
    if (chops > 63) return 0;
    if (worker_idx >= (1ULL << chops)) return 0;        /* more workers than partitions */

    /* this worker's own scratch line, by its index within the unit */
    u64 base = *(const u64 *)(arena_base + ARENA_BASE_IDX);
    sat3_u8 *enc = (sat3_u8 *)(arena_base + ARENA_SCRATCH + ARENA_SCRATCH_SZ * (worker_idx - base));

    sat3_u64 z = 0;
    int r = sat3_solve_partition(cl, hdr, worker_idx, &z, enc, abort_flag, abort_poll);

    if (r == 1) {
        /* tell the other lanes of this unit to stop (README 7.4) */
        *abort_flag = 1;
        cbo_clean(arena_base + ARENA_ABORT);
        return (1ULL << 63) | z;
    }
    return 0;                                           /* unsatisfiable here, or stopped */
}
