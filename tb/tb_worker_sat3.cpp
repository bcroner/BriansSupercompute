// The worker's getfactors solver core (sw/unit/getfactors/worker_sat3.c), built
// for the host and checked partition by partition against exhaustive search:
// for random instances and every partition of their search space, the ported
// solver must report satisfiable exactly when some assignment in that partition
// satisfies the formula, and every witness it reports must satisfy the formula
// and lie inside the partition it was given.
//
// Then, on instances whose partitions are large (20-24 variables in 128
// partitions), that the relaxation really does prune: the solver must settle a
// partition in far fewer relaxations than a sweep of it evaluates assignments.
//
//   make worker-sat3    (tb/tb_worker_sat3.cpp)
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#define SAT3_STEP_COUNTER 1

static unsigned char ARENA_MEM[0x12000 + 0x400 * 256];
#define ARENA_ADDR ((unsigned long)ARENA_MEM)

extern "C" {
#include "../sw/unit/getfactors/worker_sat3.c"
}

static bool satisfies(const sat3_clause_t* cl, u32 k, u64 z) {
    for (u32 c = 0; c < k; c++) {
        bool ok = false;
        for (int j = 0; j < 3; j++) {
            int l = cl[c].lit[j];
            if (!l) continue;
            u32 v = (u32)(l > 0 ? l - 1 : -l - 1);
            u32 b = (u32)((z >> v) & 1UL);
            if ((l > 0 && b) || (l < 0 && !b)) { ok = true; break; }
        }
        if (!ok) return false;
    }
    return true;
}

int main(int argc, char** argv) {
    unsigned seed = argc > 1 ? (unsigned)atoi(argv[1]) : 1;
    int iters     = argc > 2 ? atoi(argv[2]) : 2000;
    long checked  = 0;

    for (int it = 0; it < iters; it++) {
        srand(seed * 1000003u + (unsigned)it);
        u32 n     = 4 + (u32)(rand() % 11);              // 4 .. 14 variables
        u32 chops = (u32)(rand() % (int)(n + 1));        // 1 .. 2^n partitions
        u32 k     = 1 + (u32)(rand() % 48);

        std::vector<sat3_clause_t> cl(k);
        for (u32 c = 0; c < k; c++) {
            for (int j = 0; j < 3; j++) {
                if (rand() % 10 == 0) { cl[c].lit[j] = 0; continue; }   // FALSE padding
                int v = 1 + rand() % (int)n;
                cl[c].lit[j] = (i16)((rand() & 1) ? v : -v);
            }
            cl[c].pad = 0;
        }

        sat3_header_t h{};
        h.num_vars = n; h.num_clauses = k; h.chops = chops; h.total_workers = 1u << chops;
        memset(ARENA_MEM, 0, sizeof ARENA_MEM);
        memcpy(ARENA_MEM + HDR_OFF, &h, sizeof h);
        memcpy(ARENA_MEM + CLAUSE_OFF, cl.data(), k * sizeof(sat3_clause_t));

        u64 parts = 1UL << chops, free_bits = n - chops;
        u64 last  = parts > 256 ? 256 : parts;           // at most one die unit's worth
        for (u64 w = 0; w < last; w++) {
            u64 got = getfactors_worker_main(w, ARENA_ADDR);

            u64 want = 0;                                 // exhaustive over this partition
            for (u64 low = 0; low < (1UL << free_bits); low++)
                if (satisfies(cl.data(), k, (w << free_bits) | low)) { want = R_WITNESS | ((w << free_bits) | low); break; }

            bool got_sat = (got >> 63) != 0, want_sat = (want >> 63) != 0;
            if (got_sat != want_sat) {
                std::printf("FAIL: n=%u k=%u chops=%u partition=%lu: solver says %s, search says %s\n",
                            n, k, chops, w, got_sat ? "satisfiable" : "not satisfiable",
                            want_sat ? "satisfiable" : "not satisfiable");
                return 1;
            }
            if (got_sat) {
                u64 z = got & ~R_WITNESS;
                if (!satisfies(cl.data(), k, z)) { std::printf("FAIL: witness 0x%lx does not satisfy\n", z); return 1; }
                if ((z >> free_bits) != w)       { std::printf("FAIL: witness 0x%lx outside partition %lu\n", z, w); return 1; }
            }
            checked++;
        }
    }
    std::printf("worker-sat3: %d instances, %ld partitions, every one matches exhaustive search\n", iters, checked);

    // Pruning: big partitions, the same answer as a sweep, in far fewer steps.
    long relax = 0, swept = 0;
    for (int it = 0; it < 24; it++) {
        srand(seed * 7919u + (unsigned)it);
        u32 n = 20 + (u32)(rand() % 5), chops = 7, k = 24 + (u32)(rand() % 120);
        std::vector<sat3_clause_t> cl(k);
        for (u32 c = 0; c < k; c++) {
            for (int j = 0; j < 3; j++) { int v = 1 + rand() % (int)n; cl[c].lit[j] = (i16)((rand() & 1) ? v : -v); }
            cl[c].pad = 0;
        }
        sat3_header_t h{};
        h.num_vars = n; h.num_clauses = k; h.chops = chops; h.total_workers = 1u << chops;
        memset(ARENA_MEM, 0, sizeof ARENA_MEM);
        memcpy(ARENA_MEM + HDR_OFF, &h, sizeof h);
        memcpy(ARENA_MEM + CLAUSE_OFF, cl.data(), k * sizeof(sat3_clause_t));

        u64 free_bits = n - chops;
        for (u64 w = 0; w < 4; w++) {
            unsigned long before = sat3_relaxations;
            u64 got = getfactors_worker_main(w, ARENA_ADDR);
            relax += (long)(sat3_relaxations - before);

            u64 want = 0;
            for (u64 low = 0; low < (1UL << free_bits); low++) {
                swept++;
                if (satisfies(cl.data(), k, (w << free_bits) | low)) { want = R_WITNESS | ((w << free_bits) | low); break; }
            }
            if ((got >> 63) != (want >> 63)) {
                std::printf("FAIL: n=%u k=%u partition=%lu: solver and search disagree\n", n, k, w);
                return 1;
            }
            if ((got >> 63) && !satisfies(cl.data(), k, got & ~R_WITNESS)) {
                std::printf("FAIL: witness does not satisfy\n"); return 1;
            }
        }
    }
    std::printf("worker-sat3: 96 partitions of 2^13-2^17: %ld relaxations against %ld assignments swept\n", relax, swept);
    if (relax * 10 > swept) {                     // the closure has stopped pruning
        std::printf("FAIL: the relaxation is not pruning (expected at least 10x fewer steps than a sweep)\n");
        return 1;
    }
    return 0;
}
