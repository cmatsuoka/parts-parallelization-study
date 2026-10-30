# Validating the DSL

How a change to the lifecycle rules is *checked*, rather than merely reviewed.

Related: [dsl-design.md](dsl-design.md) for what the DSL expresses, and
[plan.md](plan.md) for the implementation order.

---

## 1. The problem: the specification gap

There are two artefacts in the pipeline — the DSL and the runtime — and a third that
checks them: the TLA+ model. The question is how the model is connected to them.

The naive approach is to compare two models:

```
TLA+ model of the Python  ──✗ unproven──►  Python code
        │
        ▼
    PlanPython = PlanDSL   ✓ proved
        │
        ▼
     DSL ≡ Python   ← only as good as the link above
```

If the model of the Python is wrong, the comparison is between two models and says
nothing about the code. **Modelling the current implementation is itself a refinement
claim**, and closing it deductively means proving the model against real Python —
enormous, brittle work.

The way out is to **invert the emphasis**:

| Claim | Best tool | Why |
|---|---|---|
| Parallel execution == serial execution, for **all** interleavings | **TLC on the generated model** | No test campaign can cover a factorial space |
| The new runtime == the current runtime, on real inputs | **Differential testing** | Tests the *actual* behaviour, not a model of it |
| The DSL planner == the current planner | **Differential testing**, then a model for exhaustiveness | The planner is a pure function of (spec, state) — perfectly testable |
| The model faithfully describes the code | **Trace conformance** | Instrument the code, check its traces against the model |

The formal method proves the concurrency safety; differential testing proves the
equivalence to the existing code. **Treating either as doing the other's job is the
mistake to avoid.**

---

## 2. The evidence ladder

Not all of this needs doing. The target is L0 + L1 + L2 + L3, with L4 for the
annotations only, because extraction is tractable there.

| Level | Establishes | Cost | Mechanism |
|---|---|---|---|
| **L0** | Same final result on tested inputs | Low | Differential testing over the parts-spec space |
| **L1** | Same *plan* | Low–medium | Differential test of plan outputs; then a model where both planners are functions and `PlanPython = PlanDSL` is an invariant |
| **L2** | Parallel scheduler safe for all interleavings, any `MaxPar` | Medium | TLC on the generated model (convergence invariant) |
| **L3** | The real code's behaviours are all behaviours of the model | Medium | Trace conformance |
| **L4** | The model matches the code *by construction* | High | Extraction of resource annotations from `part_handler.py` |
| **L5** | Full deductive equivalence of the planners | Very high | TLAPS — realistically not worth it |

L5 is listed for completeness and is not recommended.

---

## 3. One model, two implementations

The comparison of two planners is done **inside one model**, as values, not by
comparing two specification files:

```tla
PlanPython(spec, st) == ...    \* transcribed from sequencer.py
PlanDSL(spec, st) == ...        \* generated from the DSL

PlansAgree == PlanPython(spec, state) = PlanDSL(spec, state)
```

with `INVARIANT PlansAgree`. TLC then checks the agreement exhaustively over the
bounded abstraction of specs and states — much stronger than eyeballing two files
side by side.

**Caveat, and it is the important one:** this compares the *model of* the Python
planner with the DSL planner. It does not compare the Python planner itself. That
gap is covered by L0/L1 differential testing, not by this check.

---

## 4. The generated model, and the property to check

The TLA+ model is **generated from the DSL**, so the proof applies to exactly what
ships. It is parameterised by the DSL programme:

```tla
CONSTANTS Actions, Resources, ReadSet, WriteSet, Deps
CONSTANT MaxPar
VARIABLES running, results, done

Ready == {a \in Actions : Predecessors(a) \subseteq Done /\ NoConflict(a, running)}
Next == \E a \in Ready : Start(a) \/ Complete(a)

Converges == done => obs = Canonical(Plan)
```

`Canonical` is a **pure fold over the plan** — the serial result, computed with no
concurrency in it. The property is a *terminal-state* invariant, not a refinement
check; see
[`lifecycle/tla-plus.md` §3.3](../../lifecycle/tla-plus.md#33-refinement-checking--and-a-caveat)
for why TLC's refinement mode does not express this cleanly.

TLC checks `Converges` for `MaxPar ∈ {1, 2, 3}` — or, better, proves it
*independent* of `MaxPar`, which is the stronger and more useful statement: **the
result does not depend on how much parallelism you asked for.**

### 4.1 The scheduler is the interpreter; the DSL is data

This is what makes the guarantee transferable. The model checks the *scheduler* for
any programme satisfying the side-conditions; the DSL programme is data, and the
side-conditions are checked statically on it. So:

> Adjusting the rules is safe because the check on the data is automated.

---

## 5. The annotation problem

The read/write sets are the model's weakest link, and the one place where a
hand-maintained artefact will rot.

If `stage` is annotated as writing `stage_tree` but in fact also mutates
`backstage`, the model proves nothing about `backstage`, and no amount of model
checking will reveal it.

**The sets must be extracted from the source.** An analysis of
`craft_parts/executor/part_handler.py` that records, per step, which trees are read
and which are written would keep the model current. The compiler can then check the
declared sets against the extracted ones, and fail the build on a mismatch.

This is the only place where L4 (by construction) is realistically achievable, and it
is where it matters most.

---

## 6. Differential testing

`hypothesis` is already a craft-parts test dependency, so this fits the existing
infrastructure.

**What to compare:** the *observation* — path → content digest — not inode numbers,
mtimes, or directory ordering. Comparing the wrong thing produces phantom failures.

**What to generate:** random parts specifications *and* random prior states —
dirty, outdated, rerun combinations, dependency graphs, part counts.

**Two comparisons:**

1. **Plans.** The DSL planner's plan against the current `Sequencer`'s plan. On the
   *set* of actions, not the sequence: the current implementation expands a part's
   dependencies by iterating a `set`, and `Part` uses identity hashing, so the
   expansion order varies between processes. The plan's *content* is deterministic;
   its *order* is not.
2. **Results.** The parallel runtime's final observation against the serial one's.

That second discovery is itself informative: the current serial implementation
already relies on the actions it performs being order-insensitive. The plan is
nondeterministic in order and the build still works — which is evidence for the
confluence property the model has to prove.

---

## 7. Trace conformance

Instrument the Python to emit, per action, the action taken and the resulting
abstract state. Express the recorded trace as a TLA+ temporal formula — a
conjunction of the step relations over the recorded states — and check that the spec
admits it.

The useful direction is *"every observed behaviour is a behaviour of the spec"*. The
converse — *"the spec has no extra behaviours"* — does not follow from tracing, and
is covered instead by the model being written from the code, reviewed, and — for the
annotations — extracted mechanically.

---

## 8. What "validated" means at each level

| Artefact | Validated by | Strength |
|---|---|---|
| DSL source | Schema validation + compiler checks | Structural only |
| `lifecycle.bc` | Compiler checks; hash recorded | Structural only |
| Generated TLA+ | TLC: convergence invariant, for all `MaxPar` | **Proof over all interleavings** |
| Runtime interpreter | Differential testing against the current implementation | Empirical, over the tested space |
| Annotations | Extraction from `part_handler.py` | By construction |
| Whole change | Existing craft-parts test suite must pass unchanged | Backwards compatibility |

Note the shape: the **concurrency** claim is proved; the **equivalence to the
existing code** is tested. That is the correct division of labour, and it should be
stated plainly rather than blurred into a single word like "verified".
