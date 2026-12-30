// Freestanding RV64IMAC (no FPU, no libc, no heap) getfactors 3SAT partition worker.
// Fits inside a single 2 KB worker slice of the 32 KB lane cache.
//
// Arena layout relative to _start (arena_base):
//   +0x0000 .. +0x07F7 : worker code + stack + small rodata
//   +0x07F8            : u64 base_hartid (NL + 1)
//   +0x0800 .. +0x107FF: per-worker 256-byte private stack (up to 256 workers)
//   +0x10800           : sat3_header_t (num_vars, num_clauses, chops, total_workers)
//   +0x10820           : packed 3SAT clauses (int16_t lit[3], int16_t pad per clause)
//   +0x11000           : u64 results[256] (0 = UNSAT in partition, (1ULL<<63)|Z = SAT witness)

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

static inline u32 eval_formula(const sat3_clause_t* clauses, u32 num_clauses, u64 z) {
    for (u32 c = 0; c < num_clauses; c++) {
        i16 l0 = clauses[c].lit[0];
        i16 l1 = clauses[c].lit[1];
        i16 l2 = clauses[c].lit[2];

        u32 v0 = (u32)(l0 > 0 ? l0 - 1 : -l0 - 1);
        u32 b0 = (u32)((z >> v0) & 1ULL);
        if ((l0 > 0 && b0) || (l0 < 0 && !b0)) continue;

        u32 v1 = (u32)(l1 > 0 ? l1 - 1 : -l1 - 1);
        u32 b1 = (u32)((z >> v1) & 1ULL);
        if ((l1 > 0 && b1) || (l1 < 0 && !b1)) continue;

        u32 v2 = (u32)(l2 > 0 ? l2 - 1 : -l2 - 1);
        u32 b2 = (u32)((z >> v2) & 1ULL);
        if ((l2 > 0 && b2) || (l2 < 0 && !b2)) continue;

        return 0U; // Clause unsatisfied
    }
    return 1U;
}

u64 getfactors_worker_main(u64 worker_idx, u64 arena_base) {
    const sat3_header_t* hdr = (const sat3_header_t*)(arena_base + 0x10800ULL);
    const sat3_clause_t* clauses = (const sat3_clause_t*)(arena_base + 0x10820ULL);

    u32 nvars = hdr->num_vars;
    u32 nclauses = hdr->num_clauses;
    u32 chops = hdr->chops;

    if (nvars == 0 || nvars > 62) return 0ULL;
    if (chops > nvars) chops = nvars;

    // Partition Z: the top `chops` bits are fixed to `worker_idx` (for worker_idx < 2^chops),
    // and the worker sweeps the remaining (nvars - chops) low bits.
    u64 num_partitions = 1ULL << chops;
    if (worker_idx >= num_partitions) return 0ULL;

    u32 free_bits = nvars - chops;
    u64 sub_space = 1ULL << free_bits;
    u64 prefix = worker_idx << free_bits;

    for (u64 low = 0; low < sub_space; low++) {
        u64 z = prefix | low;
        if (eval_formula(clauses, nclauses, z)) {
            return (1ULL << 63) | z; // Found satisfying assignment Z in this partition
        }
    }
    return 0ULL; // UNSAT in this partition
}
