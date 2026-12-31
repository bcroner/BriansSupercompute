# The getfactors solver on a worker

`sw/unit/getfactors/worker_sat3.c`: the solver core of
[getfactors](https://github.com/bcroner/getfactors) (`3SATBaseConsole.cpp`,
`SATSolver_isSat`) running on one worker for one partition of the search space
Z, which is what spec 7.4 asks of the workers. Freestanding RV64IMAC + Zicbom:
no FPU, no libc, no heap, 1,156 bytes of code and 512 bytes of state.

## The method

getfactors' own description ([README](https://github.com/bcroner/getfactors),
[0002]-[0003]): the bits of Z from n-1 down to an index `ix` are assigned and
the bits below it are zero. Every clause that has no satisfied literal yields
information about the unassigned ones:

| literals of the clause left unassigned | what it gives |
|---|---|
| none | the clause is falsified: this prefix cannot be completed |
| one (a) | a unit clause: `a` must hold |
| two (a, b) | a 2SAT clause `(a OR b)` |
| three | nothing yet |

If that 2SAT instance is satisfiable and `ix` is 0, every variable is assigned
and the values in Z satisfy the instance. If it is satisfiable and `ix` is above
0, `ix` goes down by one. If it is not satisfiable, no completion of this prefix
can satisfy the instance, so every bit below `ix` is cleared and 1 is added at
`ix` with its carries, which skips the whole subtree. A carry out of the
partition's top bit ends the partition as not satisfiable.

The pruning is sound in both directions: the 2SAT instance is implied by the
3SAT instance under the partial assignment, so "not satisfiable" rules the
subtree out, and at `ix` 0 there are no unassigned literals left, so
"satisfiable" means Z itself satisfies every clause.

## In a worker

* **Literals as nodes.** Variable `v` taking the value a literal needs is node
  `2v + (literal is positive)`; its negation is the node with the low bit
  flipped. A clause `(a OR b)` adds `~a -> b` and `~b -> a`, a unit clause `(a)`
  adds `~a -> a`.
* **One 64-bit mask per node.** `reach[node]` is the set of nodes it reaches,
  closed transitively in place (Warshall over at most 64 nodes). The instance is
  unsatisfiable exactly when some variable's two nodes reach each other.
* **Fits the slice.** 2n nodes must fit one 64-bit mask, so up to 32 variables:
  64 masks, 512 bytes, inside the 2 KB a worker has of its lane's cache (spec
  4.1). Above 32 variables the worker sweeps its partition instead, which needs
  no state at all.
* **Giving up.** A worker checks the unit's stop flag before every step of the
  descent (and every 4,096 assignments in the sweep), dropping the line from the
  lane cache first with `cbo.inval` because a controller writes it (spec 4.4).
  It then returns bit 62 instead of a result, and its unit controller counts it.

## Checked against exhaustive search (`make worker-sat3`)

`tb/tb_worker_sat3.cpp` builds the same file for the host and runs it over
random instances (4-14 variables, up to 48 clauses with FALSE padding, every
partition count from 1 to 2^n): for every partition, the solver must report
satisfiable exactly when some assignment in that partition satisfies the
formula, every witness must satisfy the formula, and every witness must lie
inside the partition the worker was given.

It then checks on larger instances (20-24 variables in 128 partitions) that the
relaxation is really pruning, by counting the relaxations the solver needs
against the assignments a sweep of the same partitions evaluates:

```
worker-sat3: 400 instances, 29821 partitions, every one matches exhaustive search
worker-sat3: 96 partitions of 2^13-2^17: 674 relaxations against 3687815 assignments swept
```

What the test catches, confirmed by breaking the solver on purpose:

| broken | caught |
|---|---|
| the unit-clause implication reversed | yes: partitions come back not satisfiable that the search satisfies |
| a falsified clause ignored instead of ending the prefix | yes: partitions come back satisfiable that the search does not |
| the transitive closure left out | no: 674 relaxations become 1,856, still far inside the test's 10x floor |
| one of the two implications of a 2SAT clause left out | no: 674 become 1,638, likewise |

The last two cost pruning but not correctness: a weaker relaxation rules out
fewer subtrees, so the search still ends with the right answer, just later. The
counting step guards only against the relaxation ceasing to prune altogether.
Clearing the bits below `ix` after a carry, which the reference does, is
likewise not caught: those bits are already zero whenever the carry runs.

## What the pruning is worth

The same build, on partition 0 of random instances, counting the relaxations the
solver needs against the assignments a sweep of that partition evaluates:

| variables | partitions | partition size | solver | sweep |
|---|---|---|---|---|
| 24, 100 clauses | 128 | 2^17 | not satisfiable in 8 relaxations | not satisfiable after 131,072 assignments |
| 24, 60 clauses | 128 | 2^17 | not satisfiable in 2 relaxations | not satisfiable after 131,072 assignments |
| 26, 120 clauses | 128 | 2^19 | not satisfiable in 2 relaxations | not satisfiable after 524,288 assignments |
| 24, 30 clauses | 128 | 2^17 | satisfiable in 143 relaxations | satisfiable after 12,473 assignments |

A relaxation is not free: at 14 variables it is a 28-node closure, some 20,000
instructions, and the 16 workers of a lane share one cache, so on the small
instance the die run uses (14 variables, 2^7 assignments per worker) sweeping is
the cheaper of the two and the die run is about a quarter slower than it was with
the sweep. The pruning pays from a few thousand assignments per partition
upward, which is where a 65,536-worker die on a real instance sits: 2^16
partitions of a 40-variable instance are 2^24 assignments each.
