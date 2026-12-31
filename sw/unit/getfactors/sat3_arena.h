// The worker arena: where the unit's getfactors job lives in unit RAM.
// Included from C and from assembly (entry.S, sw/die/unit_ctrl.S), so it holds
// nothing but #defines.
//
// Everything is an offset from the arena base (ARENA in sw/die/die.h, the
// worker image's _start). Lines are 128 bytes (README 4.1); a line is never
// shared between two lanes, because lanes are not coherent with each other
// (README 4.4): the per-worker regions are grouped 16 to a line in worker
// order, so each line belongs to one lane.
#ifndef SAT3_ARENA_H
#define SAT3_ARENA_H

#define ARENA_MAX_WORKERS 256               /* 16 lanes x 16 workers */

#define ARENA_CODE        0x00000           /* the worker image, _start first */
#define ARENA_CODE_MAX    0x04000           /* 16 KB (link.ld asserts it fits) */

#define ARENA_BASE_IDX    0x04000           /* u64: this unit's first global worker index */
#define ARENA_BASE_HART   0x04008           /* u64: hart id of worker 0 (NL + 1) */

#define ARENA_STACKS      0x04800           /* 256 bytes of stack per worker */
#define ARENA_STACK_SZ    0x100

#define ARENA_HEADER      0x14800           /* sat3_header_t */
#define ARENA_CLAUSES     0x14820           /* sat3_clause_t per clause (8 bytes each) */
#define ARENA_CLAUSES_MAX 0x1000            /* room for 512 clauses */

#define ARENA_RESULTS     0x15800           /* u64 per worker: (1 << 63) | Z, or 0 */
#define ARENA_ABORT       0x16000           /* u64: a witness was found; stop */
#define ARENA_SCRATCH     0x16800           /* 128 bytes per worker (the solver's scratch) */
#define ARENA_SCRATCH_SZ  0x80

#define ARENA_SIZE        0x1E800           /* total, rounded up to a line */

#endif /* SAT3_ARENA_H */
