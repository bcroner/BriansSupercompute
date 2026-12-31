// Freestanding RV64IMAC (no FPU, no libc, no heap) getfactors worker: the solver
// core of github.com/bcroner/getfactors (3SATBaseConsole.cpp, SATSolver_isSat),
// ported to one worker for one partition of the search space Z (spec 7.4).
//
// The method (getfactors' README, [0002]-[0003]): the bits of Z from n-1 down to
// an index ix are assigned; every 3SAT clause with no satisfied literal and no
// more than two unassigned ones yields a 2SAT clause (or a unit clause) over the
// unassigned variables. If that 2SAT instance is satisfiable and ix is 0, the
// values in Z satisfy the instance; if it is satisfiable and ix is above 0, ix
// goes down by one; if it is not, every bit below ix is cleared and 1 is added
// at ix with its carries, which skips the whole subtree below the prefix. A
// carry out of the partition's top bit means the partition is not satisfiable.
//
// The 2SAT instance is solved in the worker's own slice: implications over the
// 2n literals as one 64-bit reachability mask per literal (so up to 32
// variables), closed transitively, then unsatisfiable exactly when some
// variable's two literals reach each other. Above 32 variables the worker falls
// back to sweeping its partition, which needs no state at all.
//
// Arena layout relative to _start (arena_base):
//   +0x0000 .. +0x07EF : worker code + small rodata
//   +0x07F0            : u64 first global worker index of this unit
//   +0x07F8            : u64 base_hartid (NL + 1)
//   +0x0800 .. +0x107FF: per-worker 256-byte private stack (up to 256 workers)
//   +0x10800           : sat3_header_t (num_vars, num_clauses, chops, total_workers)
//   +0x10820           : packed 3SAT clauses (int16_t lit[3], int16_t pad per clause)
//   +0x11000           : u64 results[256] (0 = UNSAT in partition, (1ULL<<63)|Z = SAT
//                        witness, (1ULL<<62) = gave the partition up on the stop flag)
//   +0x11800           : u64 stop flag, its own 128-byte line: set by the unit
//                        controller once a worker has reported a witness
//   +0x12000           : per-worker 1 KB scratch (the 2SAT reachability masks)

typedef unsigned long u64;
typedef unsigned int  u32;
typedef short         i16;

typedef struct __attribute__((packed)) {
    i16 lit[3];
    i16 pad;
} sat3_clause_t;

typedef struct {
    u32 num_vars;
    u32 num_clauses;
    u32 chops;          // e.g. 8 -> 256 partitions across 16 lanes x 16 workers
    u32 total_workers;
    u64 fixed_mask;     // optional pre-assigned high bits
    u64 reserved;
} sat3_header_t;

#define HDR_OFF     0x10800UL
#define CLAUSE_OFF  0x10820UL
#define STOP_OFF    0x11800UL
#define SCRATCH_OFF 0x12000UL
#define SCRATCH_SZ  0x400UL
#define UOFF_OFF    0x07F0UL
#define MAX_MASK_N  32          // 2n literals must fit in one 64-bit mask
#define R_WITNESS   (1UL << 63)
#define R_STOPPED   (1UL << 62)

// The stop flag lives in unit RAM and is written by a controller, so the line has
// to be dropped from the lane cache before every read (spec 4.4, Zicbom).
static inline int stop_requested(u64 arena) {
    volatile u64* p = (volatile u64*)(arena + STOP_OFF);
#ifdef __riscv
    __asm__ volatile("cbo.inval (%0)" :: "r"(p) : "memory");
#endif
    return *p != 0UL;
}

static inline u32 lit_node(int l) {           // "var v takes the value this literal needs"
    u32 v = (u32)(l > 0 ? l - 1 : -l - 1);
    return 2U * v + (l > 0 ? 1U : 0U);
}

// Does Z satisfy every clause? (used by the fallback sweep)
static u32 eval_formula(const sat3_clause_t* cl, u32 k, u64 z) {
    for (u32 c = 0; c < k; c++) {
        u32 ok = 0;
        for (int j = 0; j < 3; j++) {
            int l = cl[c].lit[j];
            if (l == 0) continue;             // FALSE constant padding
            u32 v = (u32)(l > 0 ? l - 1 : -l - 1);
            u32 b = (u32)((z >> v) & 1UL);
            if ((l > 0 && b) || (l < 0 && !b)) { ok = 1; break; }
        }
        if (!ok) return 0U;
    }
    return 1U;
}

#ifdef SAT3_STEP_COUNTER
unsigned long sat3_relaxations;         // tb/tb_worker_sat3.cpp only; never built for a worker
#endif

// The 2SAT instance implied by Z with bits [ix, n) assigned: satisfiable?
// reach[] is the worker's scratch, 2n masks.
static int relaxation_sat(const sat3_clause_t* cl, u32 k, u32 n, u64 z, u32 ix, u64* reach) {
    const u32 nodes = 2U * n;
#ifdef SAT3_STEP_COUNTER
    sat3_relaxations++;
#endif

    for (u32 i = 0; i < nodes; i++) reach[i] = 1UL << i;   // reflexive

    for (u32 c = 0; c < k; c++) {
        int fl[3];
        u32 nf = 0, satisfied = 0;

        for (int j = 0; j < 3; j++) {
            int l = cl[c].lit[j];
            if (l == 0) continue;                           // FALSE constant padding
            u32 v = (u32)(l > 0 ? l - 1 : -l - 1);
            if (v >= n) continue;
            if (v >= ix) {                                  // assigned by Z
                u32 b = (u32)((z >> v) & 1UL);
                if ((l > 0 && b) || (l < 0 && !b)) { satisfied = 1; break; }
            } else {
                fl[nf++] = l;                               // still free
            }
        }
        if (satisfied) continue;
        if (nf == 0) return 0;                              // the clause is falsified
        if (nf >= 3) continue;                              // nothing implied yet

        if (nf == 1) {                                      // unit clause (a): ~a -> a
            u32 a = lit_node(fl[0]);
            reach[a ^ 1U] |= 1UL << a;
        } else {                                            // (a | b): ~a -> b, ~b -> a
            u32 a = lit_node(fl[0]), b = lit_node(fl[1]);
            reach[a ^ 1U] |= 1UL << b;
            reach[b ^ 1U] |= 1UL << a;
        }
    }

    for (u32 m = 0; m < nodes; m++)                         // transitive closure
        for (u32 i = 0; i < nodes; i++)
            if ((reach[i] >> m) & 1UL) reach[i] |= reach[m];

    for (u32 v = 0; v < n; v++) {                           // both literals in one component
        u32 t = 2U * v + 1U, f = 2U * v;
        if (((reach[t] >> f) & 1UL) && ((reach[f] >> t) & 1UL)) return 0;
    }
    return 1;
}

u64 getfactors_worker_main(u64 worker_idx, u64 arena_base) {
    const sat3_header_t* hdr = (const sat3_header_t*)(arena_base + HDR_OFF);
    const sat3_clause_t* cl  = (const sat3_clause_t*)(arena_base + CLAUSE_OFF);

    u32 n = hdr->num_vars, k = hdr->num_clauses, chops = hdr->chops;

    if (n == 0 || n > 62) return 0UL;
    if (chops > n) chops = n;

    // The top `chops` bits of Z are this worker's partition index; it searches the rest.
    u64 parts = 1UL << chops;
    if (worker_idx >= parts) return 0UL;

    u32 free_bits = n - chops;
    u64 z = worker_idx << free_bits;

    if (n > MAX_MASK_N) {                                   // fallback: sweep the partition
        u64 sub = 1UL << free_bits;
        for (u64 low = 0; low < sub; low++) {
            if ((low & 0xFFFUL) == 0 && stop_requested(arena_base)) return R_STOPPED;
            u64 cand = z | low;
            if (eval_formula(cl, k, cand)) return R_WITNESS | cand;
        }
        return 0UL;
    }

    u64 unit_off = *(const u64*)(arena_base + UOFF_OFF);     // this unit's first global index
    u64 local    = worker_idx - unit_off;
    u64* reach   = (u64*)(arena_base + SCRATCH_OFF + SCRATCH_SZ * local);

    if (free_bits == 0)                                      // the prefix fixes every variable
        return relaxation_sat(cl, k, n, z, 0, reach) ? (R_WITNESS | z) : 0UL;

    int ix = (int)free_bits - 1;

    for (;;) {
        if (stop_requested(arena_base)) return R_STOPPED;    // another worker has a witness

        if (relaxation_sat(cl, k, n, z, (u32)ix, reach)) {
            if (ix == 0) return R_WITNESS | z;               // Z satisfies the instance
            ix--;
            continue;
        }

        // Not satisfiable with this prefix: clear below ix, add 1 at ix, carry up.
        int exhausted = 1;
        while (ix < (int)free_bits) {
            if ((z >> ix) & 1UL) { z &= ~(1UL << ix); ix++; }
            else                 { z |= 1UL << ix; exhausted = 0; break; }
        }
        if (exhausted) return 0UL;                           // past the top of the partition
        if (ix > 0) z &= ~((1UL << ix) - 1UL);
    }
}
