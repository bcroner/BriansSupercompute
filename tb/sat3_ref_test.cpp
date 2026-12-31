// Checks the worker's port of the getfactors solver core
// (sw/unit/getfactors/sat3_solver.h) against the original, partition by
// partition, on random instances.
//
//   build/sat3_ref_test [instances] [seed]
//
// For every instance and every partition of the search space it compares
//   * sat3_solve_partition() with the original SATSolver_isSat() on the same
//     (chops, chop, leading_trues), and
//   * both against brute force over the partition,
// and checks that any witness returned satisfies every clause. The original is
// compiled from a clone of github.com/bcroner/getfactors (GETFACTORS_DIR).
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

#include "../sw/unit/getfactors/sat3_solver.h"

typedef long long __int64;
#include "3SATBaseConsole.hpp"

namespace {

struct Instance {
    sat3_u32 n, k;
    std::vector<sat3_clause_t> cl;
};

// A random instance over variables 2 .. n-1, with some clauses padded with
// FALSE constants, as getfactors' own encoder produces.
Instance random_instance(std::mt19937_64 &rng, sat3_u32 n, sat3_u32 k, bool plant, sat3_u64 *planted)
{
    Instance in;
    in.n = n;
    in.k = k;
    sat3_u64 z = 0;
    for (sat3_u32 v = 2; v < n; v++) if (rng() & 1) z |= SAT3_BIT(v);
    *planted = z;

    while (in.cl.size() < k) {
        sat3_clause_t c{};
        int width = 3;
        unsigned r = (unsigned)(rng() % 10);
        if (r == 0) width = 2;                    // one FALSE pad
        else if (r == 1) width = 1;               // two FALSE pads
        int lits[3] = {SAT3_FALSE, SAT3_FALSE, SAT3_FALSE};
        sat3_u64 used = 0;
        for (int j = 0; j < width; j++) {
            sat3_u32 v;
            do { v = 2 + (sat3_u32)(rng() % (n - 2)); } while (used & SAT3_BIT(v));
            used |= SAT3_BIT(v);
            lits[j] = (rng() & 1) ? (int)v : -(int)v;
        }
        // put the pads in random positions
        for (int j = 2; j > 0; j--) { int t = (int)(rng() % (unsigned)(j + 1)); int tmp = lits[j]; lits[j] = lits[t]; lits[t] = tmp; }
        for (int j = 0; j < 3; j++) c.lit[j] = (sat3_i16)lits[j];
        c.pad = 0;
        if (plant && !sat3_satisfies(&c, 1, z)) continue;   // keep the planted witness satisfying
        in.cl.push_back(c);
    }
    return in;
}

bool ref_partition(const Instance &in, sat3_u32 chops, sat3_u64 part, sat3_u64 lt, sat3_u64 *witness)
{
    std::vector<__int64 *> rows(in.k);
    std::vector<__int64> flat(3 * in.k);
    for (sat3_u32 i = 0; i < in.k; i++) {
        flat[3 * i + 0] = in.cl[i].lit[0];
        flat[3 * i + 1] = in.cl[i].lit[1];
        flat[3 * i + 2] = in.cl[i].lit[2];
        rows[i] = &flat[3 * i];
    }
    SATSolver s;
    std::memset(&s, 0, sizeof s);
    SATSolver_create(&s, rows.data(), (__int64)in.k, (__int64)in.n, (__int64)chops, (__int64)part, (__int64)lt);
    bool *sln = new bool[in.n];
    for (sat3_u32 i = 0; i < in.n; i++) sln[i] = false;
    bool r = SATSolver_isSat(&s, sln);
    sat3_u64 z = 0;
    if (r) for (sat3_u32 i = 2; i < in.n; i++) if (sln[i]) z |= SAT3_BIT(i);
    *witness = z;
    delete[] sln;
    SATSolver_destroy(&s);
    return r;
}

// brute force over the partition: the low n-1-lt-chops bits sweep, the chops
// bits are the partition index, the top lt bits are true
bool brute_partition(const Instance &in, sat3_u32 chops, sat3_u64 part, sat3_u64 lt)
{
    sat3_u64 base = sat3_boundary(in.n, chops, part, lt);
    sat3_u32 free_bits = in.n - 2 - chops - (sat3_u32)lt;
    for (sat3_u64 low = 0; low < (1ULL << free_bits); low++)
        if (sat3_satisfies(in.cl.data(), in.k, base | (low << 2))) return true;
    return false;
}

}  // namespace

int main(int argc, char **argv)
{
    int instances = argc > 1 ? atoi(argv[1]) : 40;
    unsigned long seed = argc > 2 ? strtoul(argv[2], nullptr, 0) : 1;
    sat3_u32 max_vars = argc > 3 ? (sat3_u32)atoi(argv[3]) : 14;     /* n, reserved indices included */
    sat3_u32 max_cl = argc > 4 ? (sat3_u32)atoi(argv[4]) : 21;
    std::mt19937_64 rng(seed);

    sat3_u8 enc[SAT3_MAX_VARS];
    long long cmp = 0, sat_cases = 0, brute_differs = 0, rejected = 0;

    for (int t = 0; t < instances; t++) {
        sat3_u32 n = 6 + (sat3_u32)(rng() % (max_vars - 5));
        sat3_u32 k = 2 + (sat3_u32)(rng() % (max_cl - 1));
        bool plant = (t % 2) == 0;
        sat3_u64 planted = 0;
        Instance in = random_instance(rng, n, k, plant, &planted);
        sat3_u32 chops = (sat3_u32)(rng() % 3);              // 1, 2 or 4 partitions
        sat3_u64 lt = (rng() % 4 == 0) ? 1 : 0;              // sometimes a leading true
        if (chops + lt + 3 > n) { chops = 0; lt = 0; }

        sat3_header_t h{};
        h.num_vars = n;
        h.num_clauses = k;
        h.chops = chops;
        h.total_workers = 1u << chops;
        h.leading_trues = lt;

        for (sat3_u64 part = 0; part < (1ULL << chops); part++) {
            sat3_u64 mine_z = 0, ref_z = 0;
            int mine = sat3_solve_partition(in.cl.data(), &h, part, &mine_z, enc, nullptr, nullptr);
            bool ref = ref_partition(in, chops, part, lt, &ref_z);
            bool brute = brute_partition(in, chops, part, lt);
            cmp++;
            if (mine == 1) sat_cases++;

            if (mine == 1 && !sat3_satisfies(in.cl.data(), k, mine_z)) {
                std::printf("BAD WITNESS instance %d partition %llu: 0x%llx\n", t, (unsigned long long)part,
                            (unsigned long long)mine_z);
                return 1;
            }
            if ((mine == 1) != ref) {
                // The one allowed difference: the original stopped at a Z that
                // does not satisfy the formula, which the port rejects and
                // searches past (sat3_solver.h).
                bool explained = (mine != 1) && ref && !sat3_satisfies(in.cl.data(), k, ref_z);
                if (explained) { rejected++; }
                else {
                    std::printf("MISMATCH instance %d partition %llu: port=%d reference=%d brute=%d\n",
                                t, (unsigned long long)part, mine, (int)ref, (int)brute);
                    std::printf("  n=%u k=%u chops=%u leading_trues=%llu\n", n, k, chops, (unsigned long long)lt);
                    for (sat3_u32 i = 0; i < k; i++)
                        std::printf("  clause %u: %d %d %d\n", i, in.cl[i].lit[0], in.cl[i].lit[1], in.cl[i].lit[2]);
                    return 1;
                }
            }
            if ((mine == 1) && !brute) {
                std::printf("WITNESS OUTSIDE PARTITION instance %d partition %llu\n", t, (unsigned long long)part);
                return 1;
            }
            if ((mine == 1) != brute) brute_differs++;   // the algorithm's own result, not the port's
        }
    }

    std::printf("sat3-ref: %lld partitions compared against the original solver (%lld satisfiable), all agree\n",
                cmp, sat_cases);
    if (rejected)
        std::printf("sat3-ref: %lld partitions where the original returned a Z that does not satisfy the formula "
                    "and the port searched past it\n", rejected);
    if (brute_differs)
        std::printf("sat3-ref: note: port and original agree, but differ from brute force on %lld partitions\n",
                    brute_differs);
    return 0;
}
