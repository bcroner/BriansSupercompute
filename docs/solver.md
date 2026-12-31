# The getfactors solver on the workers

`sw/unit/getfactors/sat3_solver.h` is a freestanding port of the getfactors
solver core (github.com/bcroner/getfactors, `3SATBaseConsole.cpp`:
`SATSolver_isSat` and `two_sat`), the thing this die exists to run (README
section 1). Each of the 65,536 workers solves one partition of the search space
Z. `sw/unit/getfactors/worker_sat3.c` is the worker program around it and
`sw/unit/getfactors/sat3_arena.h` is the layout of the job in unit RAM.

## Conventions, as in getfactors

* Variables are numbered from 2; indices 0 and 1 are reserved. An instance of
  *v* variables has `n = v + 2`, and bit *i* of Z is the value of variable *i*.
* A literal is the variable index, negated for a complemented literal.
  `SAT3_FALSE` (-1) is a FALSE constant that pads a clause to three literals
  and `SAT3_TRUE` (1) is a TRUE constant. Every clause holds exactly three
  values.
* The space is cut into 2^chops partitions by presetting the `chops` bits below
  the `leading_trues` top bits of Z to the partition index, which on the die is
  the worker's global index. The host picks the smallest `chops` with
  2^chops >= the die's worker count.
* ix walks down the bit positions; the clauses that the bits above ix falsify
  form a 2SAT instance, and its satisfiability decides whether ix goes down (at
  ix == 2 the assignment in Z is a witness), or Z advances past that prefix.

## What the port does differently

The worker has 2 KB of its lane's cache, no heap and no floating point (README
section 3), so:

* **The per-variable encoding vectors are not materialised.** The original
  builds, for every variable and polarity, a vector of the clauses that value
  falsifies (`cdopcell*`). The worker finds them by scanning the clause table
  instead, which every worker of a lane shares read-only. That is O(n*k) per
  propagation round instead of O(k), and in exchange a worker's whole working
  set is its registers plus one 128-byte scratch line.
* **Truth values are bitmasks** in 64-bit words, so n <= 64 (62 variables).
* **Nothing is allocated.** The only scratch is the renumbering map `two_sat`
  uses, which the caller supplies.
* **A witness is checked before it is reported.** See below.

## The witness check, and why it is there

The original returns Z as it stands when the 2SAT instance at ix == 2 is
satisfiable. Z does not carry the values that clauses with two FALSE pads force
(`always_f` / `always_t` in the original), and those are never checked against Z
below the starting ix, so the Z it returns can leave such a clause unsatisfied.
`tb/sat3_ref_test.cpp` found it on random instances with FALSE padding, for
example

```
clause 0: 2 6 3     clause 3: -1 3 7
clause 1: -1 -1 5   clause 4: -1 -1 7
clause 2: 5 -4 -8   clause 5: -1 2 -1
```

where both the original and the port reach Z = 0x6c, which leaves clause 4
(FALSE | FALSE | x7, so x7 must be true) unsatisfied.

The worker applies the forced values to Z and checks the assignment against
every clause before reporting it; a Z that still does not satisfy the formula is
not reported and the search goes on as if the 2SAT instance had failed. So
every witness this die reports satisfies the instance, which the unit
controller, the host and the testbench each check again. On the instances the
tests cover, applying the forced values has always been enough; the test counts
the times the port had to search past a witness of the original (so far: none).

## Early stop

The first worker to find a witness sets the abort flag in the arena
(`ARENA_ABORT`); every worker polls it every 256 steps of the outer loop and
gives up when it is set (README 7.4). Lanes are not coherent with each other
(README 4.4), so the worker that sets it cleans that line and a reader flushes
its own copy before each poll, both with Zicbom.

Above the unit: while it waits for its lanes, the unit controller re-reads
`J_ABORT` from HBM past its mega-lane cache now and then (one read per 2,048
doorbell polls, so the controllers do not take the mesh from their own lanes'
refills) and passes it to its workers; a unit that has a witness writes
`J_ABORT` and flushes it out to HBM before it reports. So the die stops at unit
granularity, and inside a unit at the next poll.

## Checks

| | what it does |
|---|---|
| `make sat3-ref` | runs the port and **the original solver** on the same random instances, partition by partition, and compares them, with brute force as a third opinion. Needs a clone of github.com/bcroner/getfactors (`GETFACTORS=...`). Every witness must satisfy the instance. |
| `make sat3-iss` | runs the worker **image** (the real RV64IMAC build) on the worker reference model, one partition per worker, over the instance the die run uses, and reports how many instructions each worker took. |
| `make die-getfactors` | the whole die: host, die controllers, units, lanes, workers, witness checked by the host and again by the testbench (docs/die.md). |

`sat3-ref` has compared the port with the original over some 1,700 partitions
(instances of 4 to 20 variables, 1 to 60 clauses, with and without FALSE
padding, with and without a leading true, 1 to 4 partitions) and they agree on
every one.

## Cost

From `sat3-iss` on the instance of the die run (9 variables, 12 clauses, 128
partitions): most workers finish in a few tens of thousands of instructions and
the worst takes about 150,000. On 14 variables and 64 clauses the worst worker
takes about 4.3 million. The scan-based form above is what that buys: a
precomputed occurrence index, built once per unit by the controller and shared
read-only by its 256 workers, would cut the inner loops by roughly a factor of
n at the cost of a few KB of unit RAM, and is the obvious next optimisation if
the simulated cycle counts matter.
