# Plan

The implementation plan for the declarative lifecycle, phase by phase, with the exit
criteria for each phase.

Related: [dsl-design.md](dsl-design.md), [validation.md](validation.md).

---

## The strategy in one paragraph

Author the TLA+ model **first**, to discover the rules; express those rules in the
**DSL**; then **generate** the TLA+ from the DSL and check *that*. The hand-written
model is the research artefact; the generated one is the checked artefact, and it
cannot drift from what ships. Meanwhile the **current implementation stays the
oracle**: the equivalence between the DSL runtime and the existing code is
established by differential testing, not by the model.

---

## Phase 0 — Discovery *(complete)*

**Goal:** understand the lifecycle precisely enough to state its rules.

| Artefact | Where |
|---|---|
| Investigation of the implemented lifecycle | [`lifecycle/lifecycle.md`](../../lifecycle/lifecycle.md) |
| The formal framing (T1/T2, observation model) | [`lifecycle/formalization.md`](../../lifecycle/formalization.md) |
| TLA+ primer | [`lifecycle/tla-plus.md`](../../lifecycle/tla-plus.md) |
| **TLA+ model of the current implementation**, conformance-tested | [`lifecycle/model/`](../../lifecycle/model/README.md) |

The conformance harness runs the real `craft_parts` sequencer and the TLA+ model
over the same scenarios and compares the plans. Twelve scenarios currently agree.

**Exit criteria (met):** the model reproduces the real planner's decisions for
clean states, dependency graphs, partial prior state, changed properties, and
explicit reruns.

### What Phase 0 found

- The planner is a **five-outcome cascade** whose *order* is the rule.
- The **logical clock** (per-step serials) is what makes "a dependency was
  re-staged" detectable.
- **The plan's order is nondeterministic.** `part_dependencies()` returns a `set[Part]`
  and `Part` uses identity hashing, so the dependency-expansion order varies between
  processes. The plan's *content* is deterministic; its *order* is not. This is why
  conformance compares action *sets*.
- The **dirty-report cache** of the `StateManager` is a memoisation whose
  invalidation is narrower than its inputs. It is not modelled; the analysis is in
  the model README.

---

## Phase 1 — The DSL skeleton and the compiler

**Goal:** a DSL source that expresses the lifecycle rules, and a compiler that
validates and lowers it.

1. Define the schema (pydantic, in the `craft-grammar` style) for resources,
   actions, guards, cascades and dependencies.
2. Implement the compiler's static checks
   ([dsl-design.md §6](dsl-design.md#6-what-the-compiler-checks)).
3. Implement the lowering to `lifecycle.bc`.

**Exit criteria:**

- The DSL can express the current lifecycle rules, and the compiled bytecode
  reproduces the *current* planner's decisions for the Phase 0 scenarios.
- Every compiler check has a failing test.

---

## Phase 2 — The DSL → TLA+ generator

**Goal:** the checked artefact is generated, so the proof applies to what ships.

1. Generate a TLA+ module from the DSL: the action table, read/write sets,
   dependency relation and guard outcomes become model constants.
2. Generate the scheduler model (ready set, conflict exclusion, `MaxPar` bound).
3. Generate the convergence invariant and the canonical-result fold.

**Exit criteria:**

- TLC proves `Converges` for `MaxPar ∈ {1, 2, 3}`, and ideally independently of
  `MaxPar`.
- The generated model still reproduces the stage-tree collision of
  [`lifecycle/model/`](../../lifecycle/model/README.md) — the counterexample must not
  disappear when the model is regenerated.

That second criterion is the important one: a generator that silently produces a
model which finds no bug is worse than no generator.

---

## Phase 3 — The runtime

**Goal:** an interpreter of the bytecode that executes the lifecycle.

1. **Guard evaluator** — serial, produces the plan.
2. **Scheduler** — concurrent, dispatches under a semaphore of size `MaxPar`.
3. **Serial is `MaxPar = 1`** — the same code path, not a separate one.

**Exit criteria:**

- With `MaxPar = 1`, the runtime produces byte-identical results to the current
  implementation on the Phase 0 scenarios and the existing test suite.
- With `MaxPar > 1`, the results are identical to the `MaxPar = 1` run.

The second criterion is the first empirical evidence for the whole proposal, and it
is where the stage-tree collision will surface as a real, reproducible failure.

---

## Phase 4 — Making it parallelisable for real

**Goal:** the shared-tree restructure the proof requires.

The convergence invariant will *fail* in Phase 3, because `STAGE` and `PRIME` write
destructively into a shared tree
(`craft_parts/executor/migration.py:110-128`). The fix, as derived in
[`lifecycle/parallelization.md` §6](../../lifecycle/parallelization.md#6-redesign-requirements-the-proof-forces):

1. Per-part staging trees; the shared stage tree becomes the result of a **merge**.
2. The collision check moves to the merge, where it is a precondition rather than a
   racy pre-flight check.
3. `migrate_files`'s destructive `unlink` becomes "fail if the destination exists
   with different content", so the merge is a pure function of its inputs.
4. The same for `PRIME`.

**Exit criteria:**

- TLC proves `Converges` on the restructured model, for every `MaxPar`.
- The differential test shows identical results for `MaxPar = 1` and `MaxPar = 8`.

**Note on scope:** the overlay stays serial. Its layer stack is ordered and its
mount is exclusive; parallelising it would change what an overlay *is*. This is a
negative result and is recorded as one.

---

## Phase 5 — Equivalence evidence

**Goal:** assemble the evidence that the new runtime is the old runtime, plus the
concurrency guarantee.

| Level | Artefact |
|---|---|
| L0 | Differential test: same final result |
| L1 | Differential test: same plan; plus a generated model where `PlanPython = PlanDSL` is an invariant |
| L2 | TLC: the convergence invariant, over all interleavings |
| L3 | Trace conformance between the real implementation and the model |
| L4 | Extraction of the resource annotations from `part_handler.py` |

**Exit criteria:** L0, L1, L2 and L3 in place; L4 for the annotations.

---

## Phase 6 — Making it opt-in

**Goal:** ship without changing existing behaviour.

Backwards compatibility is a hard requirement in craft-parts, so the DSL path must
be **opt-in**: the default lifecycle behaviour stays exactly as it is, and the
existing test suite must pass unchanged.

1. A project-level opt-in (a key in the project file, or a command-line flag).
2. The compiled DSL, when present, replaces the hardcoded rules; when absent,
   nothing changes.
3. The generated model is checked in CI on every change to the DSL.

**Exit criteria:**

- The existing craft-parts test suite passes unchanged.
- A project using the DSL produces the same result as one that does not.

---

## Open questions to settle before Phase 1

These are carried over from
[`lifecycle/parallelization.md` §7](../../lifecycle/parallelization.md#7-open-questions)
and they change the design, not just the details:

1. **Is the serial result canonical?** Does "the same result" mean "the result of
   the current serial implementation", or "the result of a canonical order"? The
   second is stronger and would let the parallel version ignore the alphabetical
   tie-break — but it is a different claim.
2. **What is the compatibility contract for `override-stage` / `override-prime`?**
   They run with cwd set to the shared stage/prime tree. A parallel version cannot
   reproduce that observation.
3. **What happens to in-flight actions when one fails?**
4. **Threads or processes?** The process-global state inventory points at processes.
5. **How much of craft-parts is in scope?** The `craftctl` control API mutates
   shared project variables from inside user scripts — the most user-visible
   concurrency hazard.
