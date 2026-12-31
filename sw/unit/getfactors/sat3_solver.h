// A freestanding port of the getfactors 3SAT solver core
// (github.com/bcroner/getfactors, 3SATBaseConsole.cpp: SATSolver_isSat and
// two_sat), for one partition of the search space Z.
//
// Same algorithm as the original, with the same conventions:
//
//   * variables are numbered from 2; indices 0 and 1 are reserved, so an
//     instance of v variables has n = v + 2;
//   * a literal is the variable index, negated for a complemented literal;
//     SAT3_FALSE (-1) is a FALSE constant used to pad a clause to three
//     literals and SAT3_TRUE (1) is a TRUE constant;
//   * the search space is an n-bit number Z, bit i being the value of variable
//     i, split into 2^chops partitions by presetting the `chops` bits below
//     the `leading_trues` top bits to the partition index;
//   * ix walks down the bit positions, a 2SAT instance is formed from the
//     clauses whose literals the bits above ix falsify, and its satisfiability
//     decides whether ix goes down (and at ix == 2 the assignment in Z is a
//     witness), or Z advances past this prefix.
//
// Differences from the original, forced by the worker's 2 KB of lane cache
// (README section 3) and no heap:
//
//   * the per-variable encoding vectors (cdopcell*) are not materialised. The
//     clauses a variable's value falsifies are found by scanning the clause
//     table, which every worker of a lane shares read-only. That costs O(n*k)
//     per step instead of O(k) and keeps a worker's whole working set in
//     registers plus one 128-byte scratch line.
//   * truth values are bitmasks in u64s, so n <= 64 (62 variables).
//   * nothing is allocated: the only scratch is the renumbering map `enc`,
//     which the caller supplies.
//
// The port is checked against the original solver, partition by partition, by
// tb/sat3_ref_test.cpp (`make sat3-ref`).
#ifndef SAT3_SOLVER_H
#define SAT3_SOLVER_H

#define SAT3_FALSE (-1)
#define SAT3_TRUE  (1)

#define SAT3_MAX_VARS 64        /* n, including the two reserved indices */

typedef unsigned long long sat3_u64;
typedef unsigned int        sat3_u32;
typedef short               sat3_i16;
typedef unsigned char       sat3_u8;

typedef struct __attribute__((packed)) {
    sat3_i16 lit[3];
    sat3_i16 pad;
} sat3_clause_t;

typedef struct {
    sat3_u32 num_vars;          /* n: variables + 2 reserved indices */
    sat3_u32 num_clauses;       /* k */
    sat3_u32 chops;             /* the search space is cut into 2^chops partitions */
    sat3_u32 total_workers;
    sat3_u64 leading_trues;     /* top bits of Z held true (getfactors' leading_trues) */
    sat3_u64 reserved;
} sat3_header_t;

#define SAT3_BIT(i) (1ULL << (i))

/* The j-th literal of clause c, or 0 if that position holds a constant or
   repeats a variable already seen in an earlier position (the original
   registers a clause under a variable only at that variable's first
   position). */
static inline int sat3_trigger_lit(const sat3_clause_t *c, int j)
{
    int l = c->lit[j];
    int v = l < 0 ? -l : l;
    if (v < 2 || v >= SAT3_MAX_VARS) return 0;
    for (int p = 0; p < j; p++) {
        int q = c->lit[p];
        if ((q < 0 ? -q : q) == v) return 0;
    }
    return l;
}

/* The other two literals of clause c, in the original's order. */
static inline void sat3_pair(const sat3_clause_t *c, int j, int *a, int *b)
{
    *a = (j == 0) ? c->lit[1] : c->lit[0];
    *b = (j == 2) ? c->lit[1] : c->lit[2];
}

/* Is the literal at position j falsified by is_f/is_t? */
static inline int sat3_falsified(int l, sat3_u64 is_f, sat3_u64 is_t)
{
    int v = l < 0 ? -l : l;
    return l > 0 ? (int)((is_f >> v) & 1) : (int)((is_t >> v) & 1);
}

/* Does Z satisfy every clause? (Used by the host and the testbench.) */
static inline int sat3_satisfies(const sat3_clause_t *cl, sat3_u32 k, sat3_u64 z)
{
    for (sat3_u32 c = 0; c < k; c++) {
        int ok = 0;
        for (int j = 0; j < 3; j++) {
            int l = cl[c].lit[j];
            if (l == SAT3_TRUE) { ok = 1; break; }
            if (l == SAT3_FALSE) continue;
            int v = l < 0 ? -l : l, b = (int)((z >> v) & 1);
            if ((l > 0 && b) || (l < 0 && !b)) { ok = 1; break; }
        }
        if (!ok) return 0;
    }
    return 1;
}

/* two_sat(): is the 2SAT instance implied by is_f/is_t satisfiable?
   `enc` is scratch of SAT3_MAX_VARS bytes. */
static inline int sat3_two_sat(const sat3_clause_t *cl, sat3_u32 k, sat3_u32 n,
                        sat3_u64 is_f, sat3_u64 is_t, sat3_u8 *enc)
{
    sat3_u64 used = 0;

    for (sat3_u32 i = 2; i < n; i++)
        if (((is_f >> i) & 1) || ((is_t >> i) & 1)) used |= SAT3_BIT(i);

    for (sat3_u32 c = 0; c < k; c++)
        for (int j = 0; j < 3; j++) {
            int l = sat3_trigger_lit(&cl[c], j), a, b;
            if (!l || !sat3_falsified(l, is_f, is_t)) continue;
            sat3_pair(&cl[c], j, &a, &b);
            if (a == SAT3_FALSE || b == SAT3_FALSE) continue;
            used |= SAT3_BIT(a < 0 ? -a : a) | SAT3_BIT(b < 0 ? -b : b);
        }

    sat3_u32 n2 = 2;
    for (sat3_u32 i = 2; i < n; i++)
        if ((used >> i) & 1) enc[i] = (sat3_u8)n2++;
    if (n2 <= 2) return 1;                       /* nothing to decide */

    long ix = (long)n2 - 1;
    sat3_u64 z = 0;

    for (;;) {
        sat3_u64 trues = 0, falses = 0;

        for (sat3_u32 i = 2; i < n; i++) {
            if (!((used >> i) & 1)) continue;
            if ((is_f >> i) & 1) falses |= SAT3_BIT(enc[i]);
            if ((is_t >> i) & 1) trues  |= SAT3_BIT(enc[i]);
        }
        for (long i = ix; i < (long)n2; i++)
            if ((z >> i) & 1) trues |= SAT3_BIT(i); else falses |= SAT3_BIT(i);

        int changed;
        do {
            changed = 0;
            for (sat3_u32 c = 0; c < k; c++)
                for (int j = 0; j < 3; j++) {
                    int l = sat3_trigger_lit(&cl[c], j), a, b;
                    if (!l || !sat3_falsified(l, is_f, is_t)) continue;
                    sat3_pair(&cl[c], j, &a, &b);
                    if (a == SAT3_FALSE || b == SAT3_FALSE) continue;

                    /* the clause (a | b) over compact indices */
                    int av = a < 0 ? -a : a, bv = b < 0 ? -b : b;
                    int ea = enc[av], eb = enc[bv];
                    int a_false = a < 0 ? (int)((trues >> ea) & 1) : (int)((falses >> ea) & 1);
                    int b_false = b < 0 ? (int)((trues >> eb) & 1) : (int)((falses >> eb) & 1);

                    if (a_false) {               /* ... so b must hold */
                        sat3_u64 m = SAT3_BIT(eb);
                        if (b < 0) { if (!(falses & m)) { falses |= m; changed = 1; } }
                        else       { if (!(trues  & m)) { trues  |= m; changed = 1; } }
                    }
                    if (b_false) {               /* ... so a must hold */
                        sat3_u64 m = SAT3_BIT(ea);
                        if (a < 0) { if (!(falses & m)) { falses |= m; changed = 1; } }
                        else       { if (!(trues  & m)) { trues  |= m; changed = 1; } }
                    }
                }
        } while (changed);

        int contradiction = (trues & falses & ~3ULL) != 0;

        if (!contradiction && ix == 2) return 1;
        if (!contradiction) {
            ix--;
        } else {
            while (ix < (long)n2) {
                if ((z >> ix) & 1) { z &= ~SAT3_BIT(ix); ix++; }
                else               { z |= SAT3_BIT(ix); break; }
            }
            if (ix > 0) z &= ~(SAT3_BIT(ix) - 1);
        }
        if (ix >= (long)n2) return 0;
    }
}

/* The clauses with two FALSE constants force their remaining literal
   (SATSolver_isSat's always_f / always_t). */
static inline void sat3_always(const sat3_clause_t *cl, sat3_u32 k, sat3_u64 *always_f, sat3_u64 *always_t)
{
    *always_f = 0;
    *always_t = 0;
    for (sat3_u32 c = 0; c < k; c++) {
        int nf = 0, val = 0;
        for (int j = 0; j < 3; j++) if (cl[c].lit[j] == SAT3_FALSE) nf++;
        if (nf < 2) continue;
        for (int j = 0; j < 3; j++) if (cl[c].lit[j] != SAT3_FALSE) { val = cl[c].lit[j]; break; }
        if (!val) continue;
        int v = val < 0 ? -val : val;
        if (v < 2 || v >= (int)SAT3_MAX_VARS) continue;
        if (val < 0) *always_f |= SAT3_BIT(v); else *always_t |= SAT3_BIT(v);
    }
}

/* The partition's starting Z (SATSolver_create_boundary with begin = true). */
static inline sat3_u64 sat3_boundary(sat3_u32 n, sat3_u32 chops, sat3_u64 part, sat3_u64 leading_trues)
{
    sat3_u64 z = 0;
    for (sat3_u64 i = 0; i < leading_trues; i++) z |= SAT3_BIT(n - 1 - i);
    for (sat3_u32 i = 0; i < chops; i++) {
        sat3_u64 pow2 = SAT3_BIT(chops - 1 - i);
        if (part >= pow2) { z |= SAT3_BIT(n - 1 - leading_trues - i); part -= pow2; }
    }
    return z;
}

/* SATSolver_isSat() for partition `part`. Returns 1 and the witness in *out if
   this partition contains a satisfying assignment; 0 if it does not, or -1 if
   *abort became non-zero first (another worker found one: README 7.4). `enc`
   is scratch of SAT3_MAX_VARS bytes; `abort` may be null. */
static inline int sat3_solve_partition(const sat3_clause_t *cl, const sat3_header_t *h, sat3_u64 part,
                                sat3_u64 *out, sat3_u8 *enc, const volatile sat3_u64 *abort,
                                void (*abort_poll)(const volatile sat3_u64 *))
{
    sat3_u32 n = h->num_vars, k = h->num_clauses, chops = h->chops;
    sat3_u64 lt = h->leading_trues;

    if (n < 3 || n > SAT3_MAX_VARS) return 0;
    if (chops + lt >= n) return 0;

    sat3_u64 always_f, always_t;
    sat3_always(cl, k, &always_f, &always_t);
    if (always_f & always_t) return 0;

    sat3_u64 z = sat3_boundary(n, chops, part, lt);
    long ix = (long)n - (long)lt - (long)chops - 1;

    for (long i = (long)n - 1; i > ix; i--) {
        int zb = (int)((z >> i) & 1);
        if ((zb && ((always_f >> i) & 1)) || (!zb && ((always_t >> i) & 1))) return 0;
    }

    sat3_u64 polls = 0;
    for (;;) {
        if (abort && (polls++ & 0xFF) == 0) {
            if (abort_poll) abort_poll(abort);
            if (*abort) return -1;
        }

        sat3_u64 is_f = always_f, is_t = always_t;
        for (long i = ix; i < (long)n; i++)
            if ((z >> i) & 1) is_t |= SAT3_BIT(i); else is_f |= SAT3_BIT(i);

        /* unit propagation: a falsified literal whose clause pads one of the
           other two with FALSE forces the third */
        int changed;
        do {
            changed = 0;
            for (sat3_u32 c = 0; c < k; c++)
                for (int j = 0; j < 3; j++) {
                    int l = sat3_trigger_lit(&cl[c], j), a, b;
                    if (!l || !sat3_falsified(l, is_f, is_t)) continue;
                    sat3_pair(&cl[c], j, &a, &b);
                    int nf = (a == SAT3_FALSE) + (b == SAT3_FALSE);
                    if (nf != 1) continue;
                    int val = (a == SAT3_FALSE) ? b : a;
                    int v = val < 0 ? -val : val;
                    if (v < 2 || v >= (int)SAT3_MAX_VARS) continue;
                    sat3_u64 m = SAT3_BIT(v);
                    if (val < 0) { if (!(is_f & m)) { is_f |= m; changed = 1; } }
                    else         { if (!(is_t & m)) { is_t |= m; changed = 1; } }
                }
        } while (changed);

        /* is any 2SAT clause implied at all? */
        int any = 0;
        for (sat3_u32 c = 0; c < k && !any; c++)
            for (int j = 0; j < 3; j++) {
                int l = sat3_trigger_lit(&cl[c], j), a, b;
                if (!l || !sat3_falsified(l, is_f, is_t)) continue;
                sat3_pair(&cl[c], j, &a, &b);
                if (a == SAT3_FALSE || b == SAT3_FALSE) continue;
                any = 1;
                break;
            }

        int sat2 = any ? sat3_two_sat(cl, k, n, is_f, is_t, enc) : 1;

        if (sat2 && ix == 2) {
            /* The original returns Z as it stands. Z does not carry the values
               the clauses with two FALSE pads force (always_f / always_t), and
               those are never checked against Z below the starting ix, so its
               Z can leave such a clause unsatisfied. The worker applies the
               forced values and checks the assignment; a Z that still does not
               satisfy the formula is not reported, and the search goes on as
               if the 2SAT instance had failed. (tb/sat3_ref_test.cpp counts how
               often that happens.) */
            sat3_u64 w = (z | always_t) & ~always_f;
            if (sat3_satisfies(cl, k, w)) { *out = w; return 1; }
            sat2 = 0;
        }
        if (sat2) {
            ix--;
        } else {
            while (ix < (long)n - (long)chops) {
                if ((z >> ix) & 1) { z &= ~SAT3_BIT(ix); ix++; }
                else               { z |= SAT3_BIT(ix); break; }
            }
            if (ix > 0) z &= ~(SAT3_BIT(ix) - 1);
        }
        if (ix >= (long)n - (long)lt - (long)chops) return 0;
    }
}

#endif /* SAT3_SOLVER_H */
