#!/usr/bin/env python3
"""Write a planted 3SAT instance for the die run.

    gen_instance.py NVARS NCLAUSES TOTAL_WORKERS SEED OUT.bin [FALSE_PADDED]

getfactors conventions (sw/unit/getfactors/sat3_solver.h): variables are
numbered from 2, so NVARS variables means n = NVARS + 2 and Z bit i is the
value of variable i; a literal is +/- the variable index, and FALSE_3SAT (-1)
pads a clause to three literals. With FALSE_PADDED (default 1) a few clauses
are padded with one or two FALSE constants, as getfactors' own encoder
produces.

A witness Z is planted in the partition of worker TOTAL_WORKERS - 3 (so on the
die's last unit), and every clause is satisfied by it. The file is the
sat3_header_t (chops and total_workers are filled in by the host for the die it
runs on) followed by the clauses. Prints the planted witness and how many
assignments satisfy the formula, counted here by brute force.
"""
import random
import struct
import sys

FALSE_3SAT = -1

nvars, ncl, total, seed, out = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
padded = int(sys.argv[6]) if len(sys.argv) > 6 else 1
n = nvars + 2                                   # variables 2 .. n-1
chops = max(1, (total - 1).bit_length())
assert chops + 3 <= n and nvars <= 30
rng = random.Random(seed)

# the planted witness: its top `chops` variable bits are the partition of
# worker total - 3, the rest random
free_bits = nvars - chops
z = (((total - 3) << free_bits) | rng.getrandbits(free_bits)) << 2


def lit_true(l, x):
    if l == FALSE_3SAT:
        return False
    return (l > 0) == bool(x >> abs(l) & 1)


clauses = []
while len(clauses) < ncl:
    width = 3
    if padded:
        r = rng.randrange(10)
        width = 2 if r == 0 else 1 if r == 1 else 3
    vs = rng.sample(range(2, n), width)
    lits = [v if rng.random() < 0.5 else -v for v in vs] + [FALSE_3SAT] * (3 - width)
    rng.shuffle(lits)
    if any(lit_true(l, z) for l in lits):
        clauses.append(lits)


def sat(x):
    return all(any(lit_true(l, x) for l in c) for c in clauses)


assert sat(z)
nsol = sum(1 for x in range(1 << nvars) if sat(x << 2))
with open(out, "wb") as f:
    f.write(struct.pack("<IIIIQQ", n, ncl, 0, 0, 0, 0))
    for c in clauses:
        f.write(struct.pack("<hhhh", c[0], c[1], c[2], 0))
print(f"instance: {nvars} variables (n={n}), {ncl} clauses, planted witness 0x{z:x}, "
      f"{nsol} satisfying assignments")
