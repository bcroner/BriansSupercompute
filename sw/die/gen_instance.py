#!/usr/bin/env python3
"""Write a planted 3SAT instance for the die run.

    gen_instance.py NVARS NCLAUSES TOTAL_WORKERS SEED OUT.bin [PLANT_WORKER [LOW_BITS]]

Every clause has exactly three literals over three distinct variables. A
witness Z is planted in the partition of worker TOTAL_WORKERS - 3 (so on the
die's last unit), and every clause is satisfied by it. The file is the
sat3_header_t (chops and total_workers are filled in by the host for the die it
runs on) followed by the clauses. Prints the planted witness and how many
assignments satisfy the formula, counted here by brute force.
"""
import random
import struct
import sys

nvars, ncl, total, seed, out = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
chops = max(1, (total - 1).bit_length())
assert chops <= nvars <= 30
rng = random.Random(seed)
plant = int(sys.argv[6]) if len(sys.argv) > 6 else total - 3
low = int(sys.argv[7]) if len(sys.argv) > 7 else rng.getrandbits(nvars - chops)
z = (plant << (nvars - chops)) | low

clauses = []
while len(clauses) < ncl:
    vs = rng.sample(range(1, nvars + 1), 3)
    lits = [v if rng.random() < 0.5 else -v for v in vs]
    if any((l > 0) == bool(z >> (abs(l) - 1) & 1) for l in lits):
        clauses.append(lits)


def sat(x):
    return all(any((l > 0) == bool(x >> (abs(l) - 1) & 1) for l in c) for c in clauses)


assert sat(z)
nsol = sum(1 for x in range(1 << nvars) if sat(x))
with open(out, "wb") as f:
    f.write(struct.pack("<IIIIQQ", nvars, ncl, 0, 0, 0, 0))
    for c in clauses:
        f.write(struct.pack("<hhhh", c[0], c[1], c[2], 0))
print(f"instance: {nvars} variables, {ncl} clauses, planted witness 0x{z:x} "
      f"(worker {plant}), {nsol} satisfying assignments")
