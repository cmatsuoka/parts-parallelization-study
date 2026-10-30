# Model: a checked minimal example

A small TLA+ model of the craft-parts lifecycle's essential shape, used to validate the
approach described in [../formalization.md](../formalization.md). It is **not** the
lifecycle model — it is the smallest model that reproduces the phenomenon the project
cares about, so that the modelling approach can be checked before the real work starts.

## The model

`LifecycleMini.tla` models two parts, `P1` and `P2`, each with a `BUILD` and a `STAGE`
step, and a **shared stage tree** — a set of `<<path, content>>` pairs.

Three pieces carry the argument:

| Piece | Purpose |
|---|---|
| `StageEffect(tree, e)` | The effect of one part staging into the shared tree. It *replaces* any entry at the same path — the same destructive last-writer-wins semantics as `migrate_files()`'s `unlink` + `link` (`craft_parts/executor/migration.py:110-128`). |
| `ApplyPlan(plan, tree)` | A **pure fold** over the serial plan. It computes the canonical result — the tree the serial implementation produces — without running the lifecycle. |
| `Converges` | The invariant: `done => tree = Canonical`. Every interleaving must end in the same tree the serial plan produces. |

`Plan` is the serial order `P1.build, P1.stage, P2.build, P2.stage`, so `Canonical` is
the serial result. The parallel execution is `Spec`, which lets *any* enabled action
fire.

## The constant that matters

`Shared` controls whether the two parts stage to the same path:

- `Shared = FALSE` — the parts stage to **disjoint** paths. This is the case the
  collision check is supposed to guarantee.
- `Shared = TRUE` — both parts stage to the **same** path, which is the collision case.

## Running it

Requires `tla2tools.jar` and a JDK.

```bash
java -cp /path/to/tla2tools.jar tlc2.TLC -config LifecycleMini.cfg LifecycleMini.tla
```

### Case 1 — disjoint paths (`LifecycleMini.cfg`)

```
Model checking completed. No error has been found.
15 states generated, 9 distinct states found, 0 states left on queue.
```

Every interleaving of the parallel execution converges to the canonical tree.

### Case 2 — shared path (`LifecycleMiniShared.cfg`)

```
Error: Invariant Converges is violated.
Error: The behavior up to this point is:
State 4: <Stage ...>
/\ tree = {<<"shared", P2>>}
/\ staged = {P2}
State 5: <Stage ...>
/\ tree = {<<"shared", P1>>}
/\ staged = {P1, P2}
```

TLC produces the race as a concrete trace: `P2` staged first, then `P1` staged over it,
and the final tree is `{<<"shared", P1>>}` — the *other* order would have produced
`{<<"shared", P2>>}`. The result depends on the interleaving.

This is exactly the failure mode of the craft-parts shared stage tree, reproduced in
nine states.

## What this validated

1. **The observation model works.** The stage tree as a set of `<<path, content>>`
   pairs is enough to express the interference.
2. **The canonical-result fold works.** `ApplyPlan` computes the serial result purely,
   so the property "every parallel execution ends in the serial result" is a single
   TLC-checkable invariant.
3. **The counterexample is the artefact we want.** A failing invariant yields a
   concrete, readable race trace.

## What this also showed — a caveat about TLC refinement checking

TLC's *refinement checking* mode (`SPECIFICATION` + `PROPERTY`, optionally with a
`VIEW`) was tried first and does **not** express "same final result" cleanly here:

- **Without a `VIEW`**, the naive `Spec_Parallel => Spec_Serial` fails immediately:
  the parallel execution genuinely visits intermediate states the serial one never
  visits (`built = {P2}` after `Build(P2)` when the plan says `Build(P1)` first). That
  is not a defect in the model — it is the truth about the two behaviours.
- **With a `VIEW`**, the projection collapses TLC's state exploration: the same
  configuration reported a spurious `Deadlock reached`, and a deliberately wrong
  `Canonical` still produced `No error has been found` — a *vacuous* pass.

The terminal-state invariant above avoids both problems and is what
[../formalization.md §3](../formalization.md#34-the-tla-encoding) now specifies.
